require "open3"
require "socket"
require "timeout"

# Portable process boundary for the product/controller checks. The adapter
# owns and stops its Puma. The real Linux tests use Hive::Verify::Custody.
class VerticalProofCustody
  attr_accessor :offline_guard

  def self.start!(**) = new
  def start!(**) = self
  def identity = {}
  def close! = true

  def run!(argv:, env:, chdir:, timeout:, **)
    if offline_guard && argv[1] == "launch"
      env = env.merge("RUBYOPT" => "-r#{offline_guard}")
    end
    stdout, stderr, status = Timeout.timeout(timeout + 5) do
      Open3.capture3(env, *argv, chdir: chdir, unsetenv_others: true)
    end
    [ stdout, stderr, status.exitstatus ]
  end

  def verify_listener!(port, **)
    Socket.tcp("127.0.0.1", port, connect_timeout: 2, &:close)
    true
  end
end
