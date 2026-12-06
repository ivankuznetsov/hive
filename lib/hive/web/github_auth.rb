require "json"
require "net/http"
require "openssl"
require "timeout"
require "uri"

module Hive
  module Web
    # GitHub OAuth **device flow** gate (RFC 8628). A non-loopback Hive web
    # instance's public origin is unknown at auth time (localhost today, a
    # VPS behind a tunnel tomorrow), so the callback-based web flow is a poor
    # fit: it demands a per-operator OAuth app whose redirect URI exactly
    # matches `web.origin`, plus a client secret in the environment. Device
    # flow needs only a public client_id with "Device Flow" enabled — the
    # operator enters a short code at github.com/login/device from any
    # browser, the box polls for the grant, and no client secret exists at
    # all. This also matches the paste-a-code UX the agent OAuth relay
    # already uses (see Hive::Web::AgentsAuth).
    class GithubAuth
      DEVICE_CODE_URL = URI("https://github.com/login/device/code")
      TOKEN_URL = URI("https://github.com/login/oauth/access_token")
      USER_URL = URI("https://api.github.com/user")
      GRANT_TYPE = "urn:ietf:params:oauth:grant-type:device_code".freeze

      # Bound both legs of every GitHub call. Net::HTTP defaults to a 60s read
      # timeout; on the box's small Puma pool a hung GitHub would pin a thread
      # for a full minute (or until the client gives up), so cap it tightly.
      OPEN_TIMEOUT_SEC = 5
      READ_TIMEOUT_SEC = 10

      # RFC 8628 §3.5: how many seconds a `slow_down` response adds to the
      # client's current polling interval.
      SLOW_DOWN_PENALTY = 5

      # Transport failures GitHub being slow/unreachable can produce. Mapped
      # to Hive::Error so the operator sees a stable 422 error page instead of
      # an unhandled 500. Uses transport superclasses (SystemCallError covers
      # every Errno::*, IOError covers EOFError) while individual subclasses
      # stay in `transport_reason` for safe operator diagnostics.
      NETWORK_ERRORS = [
        Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, Timeout::Error,
        SocketError, OpenSSL::SSL::SSLError, SystemCallError, IOError
      ].freeze

      TRANSPORT_ERROR_MESSAGE =
        "Could not reach GitHub. Check this host's network, DNS, and TLS configuration, then try again.".freeze

      TRANSPORT_WARNING_EVENT = "github_transport_error".freeze

      def self.transport_reason(error, total_deadline: false)
        return "total_deadline" if total_deadline

        case error
        when OpenSSL::SSL::SSLError then "tls_failure"
        when SocketError then "dns_failure"
        when Net::OpenTimeout then "open_timeout"
        when Net::ReadTimeout then "read_timeout"
        when Net::WriteTimeout then "write_timeout"
        when Timeout::Error, Errno::ETIMEDOUT then "connection_timeout"
        when Errno::ECONNREFUSED then "connection_refused"
        when Errno::ECONNRESET then "connection_reset"
        when Errno::ENETUNREACH then "network_unreachable"
        when Errno::EHOSTUNREACH then "host_unreachable"
        when EOFError then "premature_eof"
        when SystemCallError then "system_call_failure"
        else "io_failure"
        end
      end

      def self.warn_transport(logger:, operation:, error:, total_deadline: false)
        payload = {
          "event" => TRANSPORT_WARNING_EVENT,
          "operation" => operation,
          "reason" => transport_reason(error, total_deadline: total_deadline),
          "error_class" => error.class.name
        }
        logger&.warn(JSON.generate(payload))
      rescue StandardError
        nil
      end

      def initialize(config:, logger:, http: Net::HTTP)
        @config = config
        @logger = logger
        @http = http
      end

      # Sign-in needs only a client_id to START — an unset owner means the
      # box is CLAIMABLE: the first successful device-flow login writes
      # itself in as owner (Home Assistant's first-user-is-admin pattern;
      # see SessionsController#admit!). The mother-grade install path has
      # no config.yml editing step.
      def configured?
        !client_id.to_s.empty?
      end

      def claimable?
        owner.to_s.strip.empty?
      end

      # Begin a device authorization. Returns the GitHub payload Hash:
      # "device_code", "user_code", "verification_uri", "expires_in" (sec),
      # "interval" (minimum seconds between polls). The default scope only
      # identifies the operator; the Rails web app passes "repo" so the
      # granted token can also list/clone the operator's repositories.
      def start_device_flow(scope: "read:user")
        body = post_form(DEVICE_CODE_URL, "GitHub device authorization", "github_device_authorization",
                         client_id: client_id, scope: scope)
        raise Hive::Error, "GitHub device authorization failed: #{body["error_description"] || body["error"]}" if body["error"]

        %w[device_code user_code verification_uri expires_in interval].each do |key|
          raise Hive::Error, "GitHub device authorization response missing #{key}" if body[key].to_s.empty?
        end
        body
      end

      # Poll the token endpoint once for the device grant. Returns:
      #   { state: :ok, login: "alice", token: "gho_..." } — authorized
      #   { state: :pending }                       — operator hasn't approved yet
      #   { state: :slow_down, increase_by: 5 }     — add this many seconds
      #                                               to the current interval
      #   { state: :denied }                   — operator cancelled the grant
      #   { state: :expired }                  — device code expired; restart
      # Anything else raises Hive::Error. GitHub reports all of these as HTTP
      # 200 with an `error` field, not via status codes. The granted token is
      # returned so callers that asked for a broader scope (the Rails web
      # app's repo listing) can keep it; callers that only gate on identity
      # may ignore it.
      def poll_device_flow(device_code)
        body = post_form(TOKEN_URL, "GitHub device grant poll", "github_device_grant_poll",
                         client_id: client_id, device_code: device_code, grant_type: GRANT_TYPE)
        case body["error"]
        when nil
          token = body["access_token"]
          raise Hive::Error, "GitHub device grant returned no access_token" if token.to_s.empty?

          identity = identity_for_token(token)
          { state: :ok, login: identity.fetch(:login), id: identity.fetch(:id), token: token }
        when "authorization_pending" then { state: :pending }
        # RFC 8628 §3.5: `slow_down` is an ADDITIVE signal — the client must
        # raise its polling interval by SLOW_DOWN_PENALTY seconds. GitHub's
        # response carries no usable absolute interval (typically no `interval`
        # member at all), so the caller — which knows its current interval —
        # applies the penalty itself.
        when "slow_down" then { state: :slow_down, increase_by: SLOW_DOWN_PENALTY }
        when "access_denied" then { state: :denied }
        when "expired_token" then { state: :expired }
        else
          raise Hive::Error, "GitHub device grant failed: #{body["error_description"] || body["error"]}"
        end
      end

      def owner?(login)
        login.to_s.downcase == owner.to_s.downcase
      end

      # Cross-principal maintenance is stronger than ordinary admission: both
      # the current display login and GitHub's immutable numeric identity must
      # match the enrolled owner record.
      def maintenance_owner?(login, id)
        return false unless owner?(login)
        configured = owner_id
        configured.is_a?(Integer) && configured.positive? &&
          id.is_a?(Integer) && id.positive? && configured == id
      end

      private

      def http_timeouts
        { use_ssl: true, open_timeout: OPEN_TIMEOUT_SEC, read_timeout: READ_TIMEOUT_SEC }
      end

      def post_form(url, context, operation, **fields)
        req = Net::HTTP::Post.new(url)
        req["Accept"] = "application/json"
        req.set_form_data(**fields)
        res = request(req, url, operation)
        raise Hive::Error, "#{context} failed (HTTP #{res.code})" unless res.is_a?(Net::HTTPSuccess)

        JSON.parse(res.body)
      rescue JSON::ParserError
        raise Hive::Error, "#{context} returned an unparseable response"
      end

      def identity_for_token(token)
        req = Net::HTTP::Get.new(USER_URL)
        req["Accept"] = "application/vnd.github+json"
        req["Authorization"] = "Bearer #{token}"
        res = request(req, USER_URL, "github_user_lookup")
        raise Hive::Error, "GitHub user lookup failed (HTTP #{res.code})" unless res.is_a?(Net::HTTPSuccess)

        payload = JSON.parse(res.body)
        login = payload["login"]
        id = payload["id"]
        raise Hive::Error, "GitHub user lookup returned no login" if login.to_s.empty?
        unless id.is_a?(Integer) && id.positive?
          raise Hive::Error, "GitHub user lookup returned no positive numeric id"
        end

        { login: login, id: id }
      rescue JSON::ParserError
        raise Hive::Error, "GitHub user lookup returned an unparseable response"
      end

      def request(req, url, operation)
        @http.start(url.host, url.port, **http_timeouts) { |http| http.request(req) }
      rescue *NETWORK_ERRORS => e
        self.class.warn_transport(logger: @logger, operation: operation, error: e)
        raise Hive::Error, TRANSPORT_ERROR_MESSAGE, cause: nil
      end

      def client_id
        @config.dig("github", "client_id")
      end

      def owner
        @config.dig("github", "owner")
      end

      def owner_id
        @config.dig("github", "owner_id")
      end
    end
  end
end
