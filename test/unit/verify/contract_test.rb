require "test_helper"
require "hive/verify/contract"
require "hive/verify/stub_detector"

class VerifyContractTest < Minitest::Test
  Contract = Hive::Verify::Contract
  Defect = Hive::Verify::AdapterDefectError
  SHA = "a" * 40
  INFO = { "schema" => "hive-verify-adapter", "schema_version" => 1,
           "surfaces" => %w[cli web], "capabilities" => %w[launch doctor cleanup reset fuzz formal] }.freeze

  def test_info_and_surface_coverage
    assert_equal INFO, Contract.info!(JSON.generate(INFO))
    [ { "surfaces" => [] }, { "surfaces" => %w[web web] }, { "surfaces" => [ "desktop" ] },
      { "capabilities" => %w[launch doctor] }, { "capabilities" => %w[launch doctor cleanup CAPS] } ].each do |invalid|
      assert_raises(Defect) { Contract.info!(JSON.generate(INFO.merge(invalid))) }
    end
    assert_raises(Defect) { Contract.info!(JSON.generate(INFO).sub('"schema_version":1', '"schema_version":1,"schema_version":1')) }
    assert_equal %w[screenshot video], Contract.proof_kinds_missing_surfaces(%w[screenshot video terminal document], %w[worker])
    assert_equal %w[terminal], Contract.proof_kinds_missing_surfaces(%w[terminal screenshot], %w[web])
    %w[api cli worker].each { |s| assert_empty Contract.proof_kinds_missing_surfaces(%w[terminal], [ s ]) }
  end

  def test_adapter_and_docs_confined_to_real_components
    Dir.mktmpdir do |root|
      dir = File.join(root, "verify")
      features = File.join(dir, "features")
      FileUtils.mkdir_p(features)
      path = File.join(dir, "run")
      File.write(path, "#!/bin/sh\nexit 0\n")
      File.chmod(0o700, path)
      assert_equal path, Contract.adapter!(root, "verify/run")
      [ 0o644, 0o707 ].each do |mode|
        File.chmod(mode, path)
        assert_raises(Defect) { Contract.adapter!(root, "verify/run") }
      end
      File.chmod(0o700, path)
      File.symlink("verify", File.join(root, "alias"))
      assert_raises(Defect) { Contract.adapter!(root, "alias/run") }
      assert_raises(Defect) { Contract.adapter!(root, "verify/../verify/run") }
      %w[SKILL.md features/README.md features/job.md].each { |doc| File.write(File.join(dir, doc), doc) }
      docs = Contract.read_verify_docs(root, dir)
      assert_equal %w[SKILL.md features/README.md features/job.md].sort, docs.keys.sort
      assert_raises(Defect) { Contract.read_verify_docs(root, dir, max_total_bytes: 8) }
      assert_raises(Defect) { Contract.read_verify_docs(root, dir, max_file_bytes: 4) }
      assert_raises(Defect) { Hive::Verify::StubDetector.check!(path, docs) }
      File.symlink(path, File.join(features, "linked.md"))
      assert_raises(Defect) { Contract.read_verify_docs(root, dir) }
      File.rename(features, features + "-real")
      File.symlink(features + "-real", features)
      assert_raises(Defect) { Contract.read_verify_docs(root, dir) }
    end
  end

  def test_launch_validates_port_source_sha_and_mutable_paths
    Dir.mktmpdir do |dir|
      Dir.mkdir(workspace = File.join(dir, "workspace"))
      FileUtils.mkdir_p(File.join(dir, "control/runtime"))
      File.symlink(workspace, File.join(dir, "alias"))
      launch = { "schema" => "hive-verify-launch", "schema_version" => 1, "surfaces" => %w[web cli],
                 "source_sha" => SHA, "port" => 5010, "base_url" => "http://127.0.0.1:5010",
                 "instance_id" => "instance-a", "env" => { "EXAMPLE" => "private-value" },
                 "writable_paths" => [ workspace ] }
      parse = ->(value) { Contract.launch!(JSON.generate(value), source_sha: SHA, allocated_port: 5010, data_dir: dir, surfaces: %w[cli web]) }
      assert_equal launch, parse.call(launch)
      assert_equal [ "EXAMPLE" ], Contract.prompt_safe_receipt_metadata(launch).fetch("env_keys")
      refute_includes JSON.generate(Contract.prompt_safe_receipt_metadata(launch)), "private-value"
      [ dir, File.dirname(dir), File.join(dir, "control"), File.join(dir, "control/runtime"),
       File.join(dir, "alias"), File.join(dir, "missing") ].each do |path|
        assert_raises(Defect) { parse.call(launch.merge("writable_paths" => [ path ])) }
      end
      regular_file = File.join(dir, "regular-file")
      File.write(regular_file, "x")
      assert_raises(Defect) { parse.call(launch.merge("writable_paths" => [ regular_file ])) }
      [ { "source_sha" => "b" * 40 }, { "port" => 5011 }, { "base_url" => "http://example.org:5010" },
        { "base_url" => "http://127.0.0.1:5011" }, { "surfaces" => %w[cli] } ].each do |invalid|
        assert_raises(Defect) { parse.call(launch.merge(invalid)) }
      end
      assert_raises(Defect) do
        Contract.launch!(JSON.generate(launch), source_sha: SHA, allocated_port: 5010, data_dir: dir, surfaces: %w[web])
      end
      assert_raises(Defect) { Contract.adapter!(dir, "bad\0path") }
      File.write(File.join(workspace, "lifecycle.json"), "{}")
      assert_raises(Defect) { parse.call(launch) }
    end
  end

  def test_doctor_binds_health_to_source_and_instance
    receipt = { "schema" => "hive-verify-adapter-doctor", "schema_version" => 1,
                "ok" => true, "source_sha" => SHA, "instance_id" => "run-one" }
    assert_equal receipt, Contract.doctor!(JSON.generate(receipt), source_sha: SHA, instance_id: "run-one")
    assert_raises(Defect) { Contract.doctor!(JSON.generate(receipt), source_sha: SHA, instance_id: "run-two") }
    assert_raises(Defect) { Contract.doctor!(JSON.generate(receipt), source_sha: "b" * 40) }
  end
  def test_checks_placeholder_files_and_diagnostics_envelopes
    Dir.mktmpdir do |dir|
      file = File.join(dir, "run")
      File.write(file, "#!/bin/sh\nexec ./bin/fixture \"$@\"\n")
      docs = { "SKILL.md" => "Run the fixture and check the saved value." }
      assert Hive::Verify::StubDetector.check!(file, docs)
      [ "", "TODO: describe user journey" ].each do |empty_doc|
        assert_raises(Defect) { Hive::Verify::StubDetector.check!(file, docs.merge("journey.md" => empty_doc)) }
      end
      error = assert_raises(Defect) { Contract.info!("broken raw secret-value") }
      refute_includes error.message, "secret-value"
      assert_raises(Defect) { Contract.adapter!(dir, "missing") }
      assert_raises(Defect) { Contract.read_verify_docs(dir, "missing") }
    end
    static = JSONSchemer.schema(Pathname.new(Hive::Schemas.schema_path("hive-verify-doctor")))
    assert static.valid?(Hive::Schemas::ErrorEnvelope.build(schema: "hive-verify-doctor", error: Hive::UsageError.new("invalid args"), error_kind: "usage"))
    refute static.valid?({ "schema" => "hive-verify-adapter-doctor", "schema_version" => 1, "ok" => true, "source_sha" => SHA })
  end

  def test_accepts_standalone_verify_v1_schemas_and_enforces_family_consistency
    standalone_info = { "schema" => "verify-adapter", "schema_version" => 1,
                        "surfaces" => %w[web cli], "capabilities" => %w[launch doctor cleanup reset restart fuzz] }
    assert_equal standalone_info, Contract.info!(JSON.generate(standalone_info))
    assert_equal "verify", Contract.schema_family("verify-adapter")
    assert_equal "hive", Contract.schema_family("hive-verify-adapter")
    assert_nil Contract.schema_family("unknown-schema")

    Dir.mktmpdir do |parent|
      real_dir = File.join(parent, "real-data")
      link_dir = File.join(parent, "link-data")
      workspace = File.join(real_dir, "state")
      FileUtils.mkdir_p(workspace)
      File.symlink(real_dir, link_dir)

      standalone_launch = {
        "schema" => "verify-launch", "schema_version" => 1, "surfaces" => %w[web cli],
        "source_sha" => SHA, "port" => 5020, "base_url" => "http://127.0.0.1:5020",
        "instance_id" => "verify-inst-1", "env" => { "APP_DATA_DIR" => real_dir },
        "writable_paths" => [ File.join(link_dir, "state") ]
      }
      parsed = Contract.launch!(
        JSON.generate(standalone_launch),
        source_sha: SHA, allocated_port: 5020, data_dir: link_dir,
        surfaces: %w[cli web], schema_family: "verify"
      )
      assert_equal [ File.realpath(workspace) ], parsed.fetch("writable_paths")

      assert_raises(Defect) do
        Contract.launch!(
          JSON.generate(standalone_launch),
          source_sha: SHA, allocated_port: 5020, data_dir: real_dir,
          surfaces: %w[cli web], schema_family: "hive"
        )
      end
      assert_raises(Defect) do
        Contract.launch!(
          JSON.generate(standalone_launch.merge("schema" => "hive-verify-launch")),
          source_sha: SHA, allocated_port: 5020, data_dir: real_dir,
          surfaces: %w[cli web], schema_family: "verify"
        )
      end
    end

    standalone_doctor = { "schema" => "verify-adapter-doctor", "schema_version" => 1,
                          "ok" => true, "source_sha" => SHA, "port" => 5020, "instance_id" => "verify-inst-1" }
    assert_equal standalone_doctor,
                 Contract.doctor!(JSON.generate(standalone_doctor), source_sha: SHA, instance_id: "verify-inst-1", schema_family: "verify")
    assert_raises(Defect) do
      Contract.doctor!(JSON.generate(standalone_doctor), source_sha: SHA, instance_id: "verify-inst-1", schema_family: "hive")
    end

    unhealthy = { "schema" => "verify-adapter-doctor", "schema_version" => 1, "ok" => false, "source_sha" => "b" * 40 }
    assert_equal unhealthy, Contract.doctor!(JSON.generate(unhealthy), source_sha: SHA, schema_family: "verify")
  end
end
