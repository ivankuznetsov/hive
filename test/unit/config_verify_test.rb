require "test_helper"
require "hive/config"

class ConfigVerifyTest < Minitest::Test
  def test_existing_projects_receive_auto_verification
    assert_equal({ "mode" => "auto", "path" => ".hive/verify/run", "launch_timeout_sec" => 120 }, load_config({}))
    assert_equal({ "mode" => "required", "path" => "bin/run", "launch_timeout_sec" => 600 },
                 load_config("verify" => { "mode" => "required", "path" => "bin/run", "launch_timeout_sec" => 600 }))
  end

  def test_invalid_values_are_rejected_at_load_time
    [ "disabled", nil, { "mode" => "never" }, { "typo" => true },
      { "path" => "../run" }, { "path" => ".git/../run" }, { "path" => "" },
      { "path" => "/run" }, { "path" => "C:/run" }, { "path" => "a//b" },
      { "launch_timeout_sec" => 601 }, { "launch_timeout_sec" => 9 }, { "launch_timeout_sec" => "120" }
    ].each do |settings|
      error = assert_raises(Hive::ConfigError, settings.inspect) { load_config("verify" => settings) }
      assert_match(/verify/, error.message)
    end
  end

  private

  def load_config(data)
    Dir.mktmpdir do |dir|
      Dir.mkdir(File.join(dir, ".hive-state"))
      File.write(File.join(dir, ".hive-state/config.yml"), YAML.dump(data))
      Hive::Config.load(dir).fetch("verify")
    end
  end
end
