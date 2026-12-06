require "json"

module Hive
  module Verify
    module SurfaceDetector
      module_function

      def detect(source_root)
        root = File.realpath(source_root)
        package = package_metadata(root)
        packages = %w[dependencies devDependencies].flat_map do |key|
          package[key].is_a?(Hash) ? package[key].keys : []
        end
        bin = package["bin"]
        surfaces = []
        if bin.is_a?(String) || (bin.is_a?(Hash) && !bin.empty?) ||
           Dir.glob("{bin/*,cmd/*/main.go}", base: root).any? { |name| cli_entry?(root, name) }
          surfaces << "cli"
        end
        if any_file?(root, "{web/,}config/routes.rb", "next.config.{js,mjs,cjs,ts}", "vite.config.{js,mjs,ts}", "manage.py") ||
           (packages & %w[next react-dom nuxt @sveltejs/kit]).any?
          surfaces << "web"
        end
        if any_file?(root, "{api/,}openapi.{yaml,yml,json}", "{,app/}asgi.py") ||
           fastapi_app?(root) || (packages & %w[express fastify @nestjs/core]).any?
          surfaces << "api"
        end
        if any_file?(root, "config/sidekiq.yml", "{worker,workers}/*.{py,rb,js,ts}", "app/jobs/*_job.rb") ||
           (packages & %w[bull bullmq]).any?
          surfaces << "worker"
        end
        surfaces.sort
      end

      def cli_entry?(root, name)
        path = File.join(root, name)
        return false unless regular?(root, name)
        # Framework binstubs are infrastructure for a Rails app, not a separate project CLI.
        !%w[rails rake bundle setup dev rubocop brakeman].include?(File.basename(name)) &&
          (name.end_with?("/main.go") || File.executable?(path))
      end
      private_class_method :cli_entry?

      def any_file?(root, *patterns)
        patterns.any? { |pattern| Dir.glob(pattern, base: root).any? { |name| regular?(root, name) } }
      end
      private_class_method :any_file?

      def regular?(root, name)
        path = File.join(root, name)
        File.realpath(path) == path && File.file?(path)
      rescue SystemCallError
        false
      end
      private_class_method :regular?

      def fastapi_app?(root)
        %w[main.py app.py app/main.py].any? do |name|
          regular?(root, name) && File.read(File.join(root, name), 32_768).to_s.b.match?(/^\s*(?:from|import)\s+fastapi\b/)
        end
      end
      private_class_method :fastapi_app?

      def package_metadata(root)
        return {} unless regular?(root, "package.json")
        bytes = File.read(File.join(root, "package.json"), 256 * 1024 + 1)
        return {} if bytes.nil? || bytes.bytesize > 256 * 1024
        parsed = JSON.parse(bytes)
        parsed.is_a?(Hash) ? parsed : {}
      rescue JSON::ParserError, SystemCallError
        {}
      end
      private_class_method :package_metadata
    end
  end
end
