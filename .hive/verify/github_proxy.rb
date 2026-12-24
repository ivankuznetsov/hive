#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "openssl"
require "optparse"
require "socket"

# Local loopback HTTPS CONNECT stand-in for GitHub during Hive verification.
# Keeps every GitHub device-flow and API call strictly on 127.0.0.1 with an
# ephemeral in-memory CA so no live network requests occur and no private keys
# are written to disk.
class HiveVerificationGithubProxy
  ALLOWED_TARGETS = %w[github.com:443 api.github.com:443].freeze
  MAX_HEADER_BYTES = 64 * 1024
  MAX_BODY_BYTES = 256 * 1024
  IO_TIMEOUT_SEC = 5

  def self.run(argv)
    options = {}
    OptionParser.new do |parser|
      parser.on("--control-dir DIR") { |dir| options[:control_dir] = dir }
      parser.on("--ready-file PATH") { |path| options[:ready_file] = path }
    end.parse!(argv)
    new(
      control_dir: options.fetch(:control_dir),
      ready_file: options.fetch(:ready_file)
    ).serve
  end

  def initialize(control_dir:, ready_file:)
    @control_dir = File.expand_path(control_dir)
    @ready_file = File.expand_path(ready_file)
    @mutex = Mutex.new
    @auth_state = :unreachable
    @closing = false
    @threads = []
  end

  def serve
    ca_cert, ssl_context = build_tls_material
    ca_cert_path = File.join(@control_dir, "github-ca.pem")
    write_private_file(ca_cert_path, ca_cert.to_pem)

    @server = TCPServer.new("127.0.0.1", 0)
    @server.listen(32)
    port = @server.local_address.ip_port
    write_private_file(@ready_file, JSON.generate("port" => port, "ca_cert" => ca_cert_path))

    @wake_r, @wake_w = IO.pipe
    %w[TERM INT].each do |signal|
      Signal.trap(signal) do
        @closing = true
        begin
          @wake_w.write_nonblock(".")
        rescue IOError, SystemCallError
          nil
        end
      end
    end

    accept_loop(ssl_context)
  ensure
    @server&.close unless @server&.closed?
    @wake_w&.close unless @wake_w&.closed?
    @wake_r&.close unless @wake_r&.closed?
    @threads.each { |thread| thread.join(1) }
  end

  private

  def accept_loop(ssl_context)
    loop do
      break if @closing
      ready = IO.select([ @server, @wake_r ])&.first
      break if ready.nil? || ready.include?(@wake_r)

      client = @server.accept_nonblock(exception: false)
      next if client == :wait_readable

      @threads.reject! { |thread| !thread.alive? }
      thread = Thread.new(client) { |socket| handle_client(socket, ssl_context) }
      thread.report_on_exception = false
      @threads << thread
    end
  rescue IOError, Errno::EBADF, Errno::EINVAL
    nil
  rescue SystemCallError
    retry unless @closing
  end

  def handle_client(client, ssl_context)
    head, = read_http_head(client)
    method, target, = head.lines.first.to_s.strip.split(" ", 3)
    unless method == "CONNECT" && ALLOWED_TARGETS.include?(target)
      write_plain_response(client, "403 Forbidden", { "message" => "Forbidden" })
      return
    end

    client.write("HTTP/1.1 200 Connection Established\r\n\r\n")
    if target == "github.com:443" && fail_initial_device_tls?
      client.write("NOT-A-VALID-TLS-RECORD\r\n")
      return
    end

    handle_tls_request(client, ssl_context, target)
  rescue StandardError
    nil
  ensure
    client.close unless client.closed?
  end

  def fail_initial_device_tls?
    @mutex.synchronize do
      if @auth_state == :unreachable
        @auth_state = :connect_device
        true
      else
        false
      end
    end
  end

  def handle_tls_request(client, ssl_context, target)
    ssl = OpenSSL::SSL::SSLSocket.new(client, ssl_context)
    ssl.accept
    head, remainder = read_http_head(ssl)
    method, path, = head.lines.first.to_s.strip.split(" ", 3)
    content_length = head[/^Content-Length:\s*(\d+)/i, 1].to_i
    body = read_http_body(ssl, remainder, content_length)

    if target == "github.com:443"
      respond_github_web(ssl, method, path)
    else
      respond_github_api(client, ssl, method, path, body)
    end
  ensure
    ssl&.close unless client.closed? || ssl&.closed?
  end

  def respond_github_web(ssl, method, path)
    if method == "POST" && path == "/login/device/code"
      write_json(ssl, "200 OK", {
        "device_code" => "verify-device-code-01",
        "user_code" => "VERI-FY01",
        "verification_uri" => "https://github.com/login/device",
        "expires_in" => 900,
        "interval" => 0
      })
    elsif method == "POST" && path == "/login/oauth/access_token"
      write_json(ssl, "200 OK", {
        "access_token" => "verify-local-session-grant",
        "token_type" => "bearer",
        "scope" => "repo"
      })
    else
      write_json(ssl, "404 Not Found", { "message" => "Not Found" })
    end
  end

  def respond_github_api(client, ssl, method, path, body)
    if method == "GET" && path == "/user"
      @mutex.synchronize { @auth_state = :unreachable }
      write_json(ssl, "200 OK", { "login" => "verify-operator", "id" => 424_242 })
    elsif method == "GET" && (path == "/user/repos" || path.start_with?("/user/repos?"))
      reset_connection!(client)
    elsif method == "POST" && path == "/graphql"
      respond_graphql(client, ssl, body)
    else
      write_json(ssl, "404 Not Found", { "message" => "Not Found" })
    end
  end

  def respond_graphql(client, ssl, body)
    parsed = JSON.parse(body)
    number = parsed.dig("variables", "number")
    if number == 42
      reset_connection!(client)
    elsif number == 43
      write_json(
        ssl,
        "429 Too Many Requests",
        { "message" => "API rate limit exceeded" },
        headers: { "Retry-After" => "60", "X-RateLimit-Remaining" => "0" }
      )
    else
      write_json(ssl, "404 Not Found", { "message" => "Not Found" })
    end
  rescue JSON::ParserError
    write_json(ssl, "400 Bad Request", { "message" => "Invalid JSON" })
  end

  def reset_connection!(client)
    client.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [ 1, 0 ].pack("ii"))
    client.close
  rescue IOError, SystemCallError
    nil
  end

  def read_http_head(io)
    buffer = +"".b
    deadline = monotonic_now + IO_TIMEOUT_SEC
    until (boundary = buffer.index("\r\n\r\n"))
      remaining = deadline - monotonic_now
      raise "HTTP header read timed out" unless remaining.positive?
      raise "HTTP header exceeded limit" if buffer.bytesize >= MAX_HEADER_BYTES

      chunk = read_chunk(io, [ 8192, MAX_HEADER_BYTES - buffer.bytesize ].min, remaining)
      raise EOFError, "unexpected EOF reading HTTP headers" if chunk.nil?
      buffer << chunk
    end
    split = boundary + 4
    [ buffer.byteslice(0, split), buffer.byteslice(split..) || +"".b ]
  end

  def read_http_body(io, initial, content_length)
    return +"".b if content_length <= 0
    raise "HTTP body exceeded limit" if content_length > MAX_BODY_BYTES

    buffer = initial.dup.b
    deadline = monotonic_now + IO_TIMEOUT_SEC
    while buffer.bytesize < content_length
      remaining = deadline - monotonic_now
      raise "HTTP body read timed out" unless remaining.positive?

      chunk = read_chunk(io, content_length - buffer.bytesize, remaining)
      raise EOFError, "unexpected EOF reading HTTP body" if chunk.nil?
      buffer << chunk
    end
    buffer.byteslice(0, content_length)
  end

  def read_chunk(io, max_bytes, timeout)
    loop do
      result = io.read_nonblock(max_bytes, exception: false)
      case result
      when :wait_readable
        raise "socket read timed out" unless IO.select([ io ], nil, nil, timeout)
      when :wait_writable
        raise "socket write timed out" unless IO.select(nil, [ io ], nil, timeout)
      else
        return result
      end
    end
  end

  def write_json(io, status, payload, headers: {})
    body = JSON.generate(payload)
    extra = headers.map { |key, value| "#{key}: #{value}\r\n" }.join
    io.write(
      "HTTP/1.1 #{status}\r\n" \
      "Content-Type: application/json\r\n" \
      "Content-Length: #{body.bytesize}\r\n" \
      "#{extra}" \
      "Connection: close\r\n\r\n" \
      "#{body}"
    )
  end

  def write_plain_response(io, status, payload)
    write_json(io, status, payload)
  rescue IOError, SystemCallError
    nil
  end

  def build_tls_material
    ca_key = OpenSSL::PKey::EC.generate("prime256v1")
    ca_cert = create_certificate(
      subject: "/CN=Hive Verification Local CA",
      issuer: "/CN=Hive Verification Local CA",
      serial: 1,
      public_key: ca_key
    )
    add_extensions(ca_cert, ca_cert, [
      [ "basicConstraints", "CA:TRUE", true ],
      [ "keyUsage", "keyCertSign,cRLSign", true ],
      [ "subjectKeyIdentifier", "hash", false ]
    ])
    ca_cert.sign(ca_key, OpenSSL::Digest::SHA256.new)

    leaf_key = OpenSSL::PKey::EC.generate("prime256v1")
    leaf_cert = create_certificate(
      subject: "/CN=github.com",
      issuer: "/CN=Hive Verification Local CA",
      serial: 2,
      public_key: leaf_key
    )
    add_extensions(leaf_cert, ca_cert, [
      [ "basicConstraints", "CA:FALSE", true ],
      [ "keyUsage", "digitalSignature", true ],
      [ "extendedKeyUsage", "serverAuth", false ],
      [ "subjectAltName", "DNS:github.com,DNS:api.github.com", false ],
      [ "authorityKeyIdentifier", "keyid:always", false ]
    ])
    leaf_cert.sign(ca_key, OpenSSL::Digest::SHA256.new)

    context = OpenSSL::SSL::SSLContext.new
    context.cert = leaf_cert
    context.key = leaf_key
    [ ca_cert, context ]
  end

  def create_certificate(subject:, issuer:, serial:, public_key:)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = serial
    cert.subject = OpenSSL::X509::Name.parse(subject)
    cert.issuer = OpenSSL::X509::Name.parse(issuer)
    cert.public_key = public_key
    cert.not_before = Time.now - 300
    cert.not_after = Time.now + 86_400
    cert
  end

  def add_extensions(cert, issuer_cert, specs)
    factory = OpenSSL::X509::ExtensionFactory.new
    factory.subject_certificate = cert
    factory.issuer_certificate = issuer_cert
    specs.each { |name, value, critical| cert.add_extension(factory.create_extension(name, value, critical)) }
  end

  def write_private_file(path, content)
    tmp = "#{path}.tmp.#{Process.pid}"
    File.open(tmp, File::WRONLY | File::CREAT | File::TRUNC, 0o600) do |file|
      file.write(content)
      file.flush
    end
    File.rename(tmp, path)
  ensure
    File.unlink(tmp) if tmp && File.exist?(tmp)
  end

  def monotonic_now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

HiveVerificationGithubProxy.run(ARGV) if $PROGRAM_NAME == __FILE__
