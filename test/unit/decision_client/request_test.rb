require "test_helper"
require "hive/decision_client/request"

class DecisionClientRequestTest < Minitest::Test
  Request = Hive::DecisionClient::Request

  def test_canonical_text_request
    request = build(state: "é")
    expected = '{"input":"é","model":"gpt-6-luna","questions":[{"instructions":"Ready?","name":"ready","type":"predicate"}]}'
    assert_equal expected, request.body
    assert_equal Digest::SHA256.hexdigest(expected), request.digest
  end

  def test_canonical_json_does_not_depend_on_key_order_or_ruby_key_type
    state = { z: [ { a: "café", b: false }, nil, 2.5 ], a: 3 }
    equivalent = { "a" => 3, "z" => [ { "b" => false, "a" => "café" }, nil, 2.5 ] }
    request = build(state:)
    assert_equal request.body, build(state: equivalent).body
    assert_equal request.digest, build(state: equivalent).digest
    assert_includes request.body, '{"data":{"a":3,"z":[{"a":"café","b":false},null,2.5]},"type":"input_json"}'
    refute_equal request.digest, build(state: state.merge(z: state[:z].reverse)).digest
  end

  def test_question_and_image_order_are_significant
    questions = JSON.parse(File.read(File.expand_path("../../fixtures/decisions/questions.json", __dir__)))
    state = [ { "item" => 3 } ]
    images = [ "https://images.example.org/item.png", "data:image/webp;base64,YQ==" ]
    request = build(state:, questions:, images:)
    content = [
      { "type" => "input_json", "data" => state },
      *images.map { |url| { "type" => "input_image", "image_url" => url } }
    ]
    assert_equal [ { "type" => "message", "role" => "user", "content" => content } ],
                 JSON.parse(request.body).fetch("input")
    assert_equal questions, JSON.parse(request.body).fetch("questions")
    refute_equal request.digest, build(state:, questions: questions.reverse, images:).digest
    refute_equal request.digest, build(state:, questions:, images: images.reverse).digest
    refute_equal request.digest, build(state:, questions:).digest
    refute_equal request.digest, Request.new(model: "other", state:, questions:, images:, max_input_bytes: 1 << 20).digest
  end

  def test_strict_json_values_keys_and_recursion
    bad_text = "\xff".dup.force_encoding("UTF-8")
    cycle = {}
    cycle[:self] = cycle
    invalid = [
      true, false, nil, 1, 3.14, [ 2 ], [ [], {} ], { x: Object.new }, { x: :symbol },
      { "secret-field" => 1, :"secret-field" => 2 }, { 1 => "digit" }, { x: Float::NAN },
      { x: Float::INFINITY }, cycle, { bad_text => "value" }, { data: bad_text }, bad_text
    ]
    invalid.each do |state|
      error = assert_raises(Request::Invalid) { build(state:) }
      refute_includes error.message, "secret-field"
    end
    assert_raises(Request::Invalid) { build(questions: [ predicate.merge("type" => "predicate") ]) }
    assert_raises(Request::Invalid) { build(questions: [ predicate.merge(name: bad_text) ]) }
    assert_equal [ { "x" => 1 } ], JSON.parse(build(state: [ { x: 1 } ]).body).dig("input", 0, "content", 0, "data")
  end

  def test_question_names_count_length_and_uniqueness
    assert_raises(Request::Invalid) { build(questions: []) }
    assert_raises(Request::Invalid) { build(questions: [ predicate, predicate ]) }
    assert_raises(Request::Invalid) { build(questions: [ predicate.merge(name: "") ]) }
    [ "a", "é", "a.b/ !📋", "é" * 524_289 ].each do |name|
      assert_equal name, build(questions: [ predicate.merge(name:) ]).questions.first.fetch("name")
    end
    [ "x", "é" ].each do |character|
      limit = character * 1_048_576
      assert_equal limit, build(questions: [ predicate.merge(name: limit) ]).questions.first.fetch("name")
      assert_raises(Request::Invalid) { build(questions: [ predicate.merge(name: limit + character) ]) }
    end
    questions = 401.times.map { |i| predicate.merge(name: i.to_s) }
    assert_equal 400, build(questions: questions.first(400)).questions.size
    assert_raises(Request::Invalid) { build(questions:) }
  end

  def test_option_shapes_counts_and_identity
    choices = 256.times.map { |i| { value: i.to_s, description: "" } }
    levels = 11.times.map { |i| { label: i.to_s, description: "" } }
    choice = predicate.merge(type: "choice", choices: choices.first(255))
    score = predicate.merge(type: "score", levels: levels.first(10))
    assert_equal 255, build(questions: [ choice ]).questions.first.fetch("choices").size
    assert_equal 10, build(questions: [ score ]).questions.first.fetch("levels").size
    [ choice.merge(choices: choices.first(1)), choice.merge(choices:), choice.merge(choices: [ choices[0] ] * 2),
      choice.merge(choices: [ { value: 1 }, { value: true } ]),
      score.merge(levels: levels.first(1)), score.merge(levels:), score.merge(levels: [ {}, {} ]),
      score.merge(levels: [ { label: false }, { label: true } ]),
      predicate.merge(type: "noul"), predicate.except(:instructions), predicate.merge(instructions: nil) ].each do |question|
      assert_raises(Request::Invalid) { build(questions: [ question ]) }
    end
  end

  def test_character_limits_on_static_question_fields
    [ :instructions, :value, :label, :description ].each do |key|
      question_for = lambda do |text|
        case key
        when :instructions then predicate.merge(instructions: text)
        when :value, :description
          predicate.merge(type: "choice", choices: [ { value: false }, { value: true, key => text } ])
        when :label then predicate.merge(type: "score", levels: [ { label: "first" }, { label: text } ])
        end
      end
      limit = "é" * 1_048_576
      assert build(questions: [ question_for.call(limit) ])
      assert_raises(Request::Invalid) { build(questions: [ question_for.call(limit + "é") ]) }
    end
  end

  def test_message_parts_and_image_validation
    %w[png jpeg gif webp].each do |format|
      image = "data:image/#{format};base64,YQ=="
      content = JSON.parse(build(images: [ image ]).body).dig("input", 0, "content")
      assert_equal [ { "text" => "text", "type" => "input_text" },
                     { "image_url" => image, "type" => "input_image" } ], content
    end
    long_url = "https://images.invalid/" + "a" * 10_000
    assert_includes build(images: [ long_url ]).body, long_url
    [ "http://a.test/photo", "https://me@a.test/", "https:///p", "ftp://a.test/img",
      "data:image/svg+xml;base64,YQ==", "data:image/png,YQ==", "data:image/png;base64,YQ",
      "data:image/png;base64,Y Q==", "data:image/png;base64,%%%%", 1 ].each do |url|
      assert_raises(Request::Invalid) { build(images: [ url ]) }
    end
    url = "https://i.test/p"
    assert build(images: [ url ] * 16_383)
    assert_raises(Request::Invalid) { build(images: [ url ] * 16_384) }
  end

  def test_inline_json_byte_limit_uses_compact_utf8
    state = { "x" => "é" * ((262_144 - '{"x":""}'.bytesize) / 2) }
    assert_equal 262_144, JSON.generate(state).bytesize
    assert build(state:)
    assert_raises(Request::Invalid) { build(state: { "x" => state["x"] + "x" }) }
  end

  def test_inline_json_depth_and_value_limits
    state = 32.times.reduce(false) { |nested, _| { x: nested } }
    assert build(state:)
    assert_raises(Request::Invalid) { build(state: { x: state }) }
    assert build(state: { x: Array.new(9_998, 0) })
    assert_raises(Request::Invalid) { build(state: { x: Array.new(9_999, 0) }) }
  end

  def test_text_input_character_limit
    # Multibyte characters distinguish character count from byte count
    # while keeping this body under the configured 16 MiB cap.
    state = "é" + "x" * 10_485_759
    assert build(state:)
    assert_raises(Request::Invalid) { build(state: state + "x") }
    assert_raises(Request::Invalid) { build(state: state + "x", images: [ "https://i.test/p" ]) }
  end

  def test_body_cap_applies_to_exact_wire_bytes
    options = { state: "é", images: [ "data:image/png;base64,YQ==" ] }
    limit = build(**options).body.bytesize
    assert_equal limit, build(**options, max_input_bytes: limit).body.bytesize
    assert_raises(Request::TooLarge) { build(**options, max_input_bytes: limit - 1) }
  end

  private

  def build(state: "text", questions: [ predicate ], images: [], max_input_bytes: 16_777_216)
    Request.new(model: "gpt-6-luna", state:, questions:, images:, max_input_bytes:)
  end

  def predicate
    { type: "predicate", name: "ready", instructions: "Ready?" }
  end
end
