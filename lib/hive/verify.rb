require "hive"

module Hive
  module Verify
    class AdapterDefectError < Hive::Error; end
    class AmbiguousAdapterError < Hive::ConfigError; end

    autoload :Contract, "hive/verify/contract"
    autoload :Doctor, "hive/verify/doctor"
    autoload :OptOut, "hive/verify/opt_out"
    autoload :PathResolver, "hive/verify/path_resolver"
    autoload :Policy, "hive/verify/opt_out"
    autoload :Runner, "hive/verify/runner"
    autoload :StubDetector, "hive/verify/stub_detector"
    autoload :SurfaceDetector, "hive/verify/surface_detector"
  end
end
