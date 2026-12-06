require "test_helper"
require "hive/verify/surface_detector"

class VerifySurfaceDetectorTest < Minitest::Test
  def test_detects_runnable_signals_without_executing_project_code
    {
      [] => [],
      %w[bin/hive web/config/routes.rb] => %w[cli web],
      %w[config/routes.rb] => %w[web],
      %w[next.config.mjs] => %w[web],
      %w[openapi.yaml] => %w[api],
      %w[config/sidekiq.yml] => %w[worker]
    }.each do |files, expected|
      Dir.mktmpdir do |root|
        files.each do |name|
          path = File.join(root, name)
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, "")
          File.chmod(0o755, path) if name.start_with?("bin/")
        end
        assert_equal expected, Hive::Verify::SurfaceDetector.detect(root), files.inspect
      end
    end
  end
  def test_uses_package_and_python_entrypoints_and_ignores_external_symlinks
    Dir.mktmpdir do |root|
      package = File.join(root, "package.json")
      File.write(package, JSON.generate("bin" => { "app" => "app.js" }, "dependencies" => { "next" => "latest", "bullmq" => "latest" }))
      File.write(File.join(root, "main.py"), "from fastapi import FastAPI")
      assert_equal %w[api cli web worker], Hive::Verify::SurfaceDetector.detect(root)
      File.symlink("main.py", File.join(root, "openapi.yaml"))
      File.write(File.join(root, "main.py"), "print(2)")
      File.write(package, "invalid")
      assert_empty Hive::Verify::SurfaceDetector.detect(root)
    end
  end
end
