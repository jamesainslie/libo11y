# frozen_string_literal: true

require "spec_helper"
require "pathname"
require "tempfile"

RSpec.describe "Application registries at setup" do
  let(:yaml) do
    <<~YAML
      schema: libo11y.app-registry/v1
      namespace: acme
      attributes:
        acme.api.token: {type: string, sensitivity: secret, cardinality: unbounded}
    YAML
  end

  def load(*sources)
    Libo11y::Internal::SensitivityPolicy.load_app_registries(sources)
  end

  it "reads a registry from a path, a Pathname, YAML text and a compiled registry" do
    Tempfile.create(["registry", ".yaml"]) do |file|
      file.write(yaml)
      file.flush
      compiled = Libo11y::Spec::AppRegistry.compile(Libo11y::Spec::AppRegistry.parse(yaml))

      [file.path, Pathname.new(file.path), yaml, compiled].each do |source|
        expect(load(source)).to eq("acme.api.token" => Libo11y::Spec::Sensitivity::SECRET)
      end
    end
  end

  it "says a file is missing when a path does not exist" do
    expect { load("/nonexistent/o11y-registry.yaml") }
      .to raise_error(Libo11y::InvalidAppRegistry, %r{No such file or directory.*/nonexistent/o11y-registry\.yaml})
    expect { load(Pathname.new("/nonexistent/o11y-registry.yaml")) }.to raise_error(Libo11y::InvalidAppRegistry, /No such file/)
  end

  it "refuses a namespace declared twice, whatever form the registries come in" do
    compiled = Libo11y::Spec::AppRegistry.compile(Libo11y::Spec::AppRegistry.parse(yaml))

    expect { load(compiled, compiled) }.to raise_error(Libo11y::InvalidAppRegistry, /duplicate namespace "acme"/)
    expect { load(yaml, compiled) }.to raise_error(Libo11y::InvalidAppRegistry, /duplicate namespace "acme" declared in <inline> and/)
  end

  it "refuses a source that is neither" do
    expect { load(42) }.to raise_error(Libo11y::InvalidAppRegistry, /Integer/)
  end

  describe "double-quoted escapes" do
    # A registry with two attributes: the first with the given brief lines,
    # the second with a double-quoted brief.
    def registry(first_brief, second_brief = nil)
      text = "schema: libo11y.app-registry/v1\nnamespace: acme\nattributes:\n  acme.id:\n    type: string\n    sensitivity: internal\n    " \
             "cardinality: unbounded\n#{first_brief}"
      return text if second_brief.nil?

      "#{text}  acme.other:\n    type: string\n    sensitivity: internal\n    cardinality: unbounded\n    brief: #{second_brief}\n"
    end

    def parse(text)
      Libo11y::Spec::AppRegistry.parse(text)
    end

    def brief(reg, key)
      reg.attributes.fetch(key).brief
    end

    it "are checked after an apostrophe in a plain scalar" do
      text = registry("    brief: The portal's opaque user ID.\n", '"hello \/ world"')

      expect { parse(text) }.to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/)
    end

    it "are checked after an apostrophe in a block scalar" do
      text = registry("    brief: |\n      The user's ID.\n      It isn't shown.\n", '"hello \/ world"')

      expect { parse(text) }.to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/)
    end

    it "are not looked for inside a block scalar or a plain scalar" do
      block = parse(registry("    brief: >-\n      A path such as \"C:\\/tmp\" isn't an escape here.\n", '"ok"'))
      plain = parse(registry("    brief: The value \"a\\/b\" isn't quoted here.\n", '"ok"'))

      expect(brief(block, "acme.id")).to include('"C:\/tmp"')
      expect(brief(plain, "acme.id")).to include('"a\/b"')
      expect(brief(plain, "acme.other")).to eq("ok")
    end

    it "accept an escaped apostrophe after an apostrophe elsewhere" do
      reg = parse(registry("    brief: The portal's ID.\n", '"it\\\'s"'))

      expect(brief(reg, "acme.other")).to eq("it's")
    end

    it "are read in a quoted scalar that follows a tag or an anchor" do
      tagged = parse(registry("    brief: !!str \"it\\'s tagged\"\n", '&note "it\\\'s anchored"'))

      expect(brief(tagged, "acme.id")).to eq("it's tagged")
      expect(brief(tagged, "acme.other")).to eq("it's anchored")
      expect { parse(registry("    brief: !!str \"a \\/ b\"\n")) }
        .to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/)
    end

    it "are checked in a quoted scalar whose tag or anchor follows a flow indicator" do
      ["[!!str \"a \\/ b\"]", "[x, &note \"a \\/ b\"]", "{k: v, !!str \"a \\/ b\": w}", "[ !!str  &n \"a \\/ b\"]"].each do |value|
        expect { parse(registry("    brief: #{value}\n")) }
          .to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/), value
      end
    end

    it "are not looked for in a block scalar whose header follows a tag or an anchor" do
      ["!!str |", "&note >-", "!!str &note |+"].each do |header|
        reg = parse(registry("    brief: #{header}\n      \"a\\/b\" it's\n"))

        expect(brief(reg, "acme.id")).to start_with("\"a\\/b\" it's"), header
      end
    end

    it "are not looked for in a plain scalar that holds a quote after a comma or a bracket" do
      ["Use the id, \"as \\/ given\", here.", "see [\"a\\/b\"] and {\"c\\/d\"}", "it said, \"x\\/y\" twice"].each do |text|
        reg = parse(registry("    brief: #{text}\n"))

        expect(brief(reg, "acme.id")).to eq(text), text
      end
    end

    it "are checked in a quoted mapping key and in a scalar that spans lines" do
      key = "schema: libo11y.app-registry/v1\nnamespace: acme\nattributes:\n  " \
            "\"acme.\\/id\": {type: string, sensitivity: internal, cardinality: unbounded}\n"
      spanning = registry("    brief: \"first line\n      second \\/ line\"\n")

      [key, spanning].each do |text|
        expect { parse(text) }.to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/)
      end
      expect(brief(parse(registry("    brief: \"first\n      it\\'s second\"\n")), "acme.id")).to eq("first it's second")
    end

    it "are still refused when libyaml knows no such escape" do
      expect { parse(registry("    brief: \"it\\'s \\q\"\n")) }.to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/)
    end

    it "are not looked for in a comment between a tag or an anchor and its scalar" do
      ["!!str # \"C:\\/tmp\"\n      \"ok\"", "&note # \"a\\/b\" and \"\\uD800\"\n      \"ok\"", "!!str   # it's \"x\n      \"ok\""].each do |value|
        expect(brief(parse(registry("    brief: #{value}\n")), "acme.id")).to eq("ok"), value
      end
      expect { parse(registry("    brief: !!str # fine\n      \"a \\/ b\"\n")) }
        .to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/)
    end

    it "are checked in a JSON document, where no space follows the colon" do
      json = lambda do |brief|
        "{\"schema\":\"libo11y.app-registry/v1\",\"namespace\":\"acme\",\"attributes\":{\"acme.id\":{\"type\":\"string\"," \
          "\"sensitivity\":\"internal\",\"cardinality\":\"unbounded\",\"brief\":\"#{brief}\"}}}"
      end

      expect { parse(json.call("a\\/b")) }.to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/)
      expect(brief(parse(json.call("it\\'s")), "acme.id")).to eq("it's")
    end

    it "are checked in a flow mapping and after a comment that holds a quote" do
      flow = "schema: libo11y.app-registry/v1\nnamespace: acme\nattributes:\n  # the caller's id\n  " \
             "acme.id: {type: string, sensitivity: internal, cardinality: unbounded, brief: \"a \\/ b\"}\n"

      expect { parse(flow) }.to raise_error(Libo11y::Spec::AppRegistry::ParseError, /unknown escape character/)
    end
  end
  describe "a file with more than one document" do
    let(:unknown_key) { "schema: libo11y.app-registry/v1\nnamespace: acme\nsurprise: 1\nattributes: {}\n" }
    let(:valid) { "schema: libo11y.app-registry/v1\nnamespace: acme\nattributes: {}\n" }

    def kind(text)
      Libo11y::Spec::AppRegistry.parse(text)
      "ok"
    rescue Libo11y::Spec::AppRegistry::ParseError => e
      e.kind
    end

    it "reports an error of the first document before anything about a later one" do
      expect(kind("#{unknown_key}---\nkey: [unclosed\n")).to eq("unknown-key")
      expect(kind("#{unknown_key}---\nb: \"a \\/ b\"\n")).to eq("unknown-key")
      expect(kind("#{unknown_key}---\nb: 1\n")).to eq("unknown-key")
    end

    it "reports a later document that does not parse as a syntax error, and one that does as a second document" do
      expect(kind("#{valid}---\nkey: [unclosed\n")).to eq("syntax")
      expect(kind("#{valid}---\nb: \"a \\/ b\"\n")).to eq("syntax")
      expect(kind("#{valid}---\nb: 1\n")).to eq("second-document")
    end

    it "reports a character that may not be in YAML before everything else, wherever it is, as yaml.v3 does" do
      expect(kind("#{unknown_key}---\nb: \"x\u0001y\"\n")).to eq("syntax")
      expect(kind("#{valid}---\nb: 1\n---\nc: \"x\u0001y\"\n")).to eq("syntax")
      expect(kind("schema: \"x\u0001y\"\nsurprise: 1\n")).to eq("syntax")
    end

    it "stops at the second document, as Go does, whatever follows it" do
      expect(kind("#{valid}---\nb: 1\n---\nkey: [unclosed\n")).to eq("second-document")
      expect(kind("#{valid}---\nb: 1\n---\nc: \"a \\/ b\"\n")).to eq("second-document")
    end

    it "reads a file with many apostrophe escapes in one parse" do
      attributes = (1..300).map do |i|
        "  acme.k#{i}: {type: string, sensitivity: internal, cardinality: unbounded, brief: \"it\\'s #{i} \\\\'x\\\\\\'\"}\n"
      end
      text = "schema: libo11y.app-registry/v1\nnamespace: acme\nattributes:\n#{attributes.join}"
      parses = 0
      allow(Psych::Parser).to receive(:new).and_wrap_original do |original, *arguments|
        parses += 1
        original.call(*arguments)
      end

      registry = Libo11y::Spec::AppRegistry.parse(text)

      expect(parses).to eq(1)
      expect(registry.attributes.fetch("acme.k7").brief).to eq("it's 7 \\'x\\'")
    end

    it "leaves alone a value that only looks like its stand-in for the apostrophe escape" do
      # \x5c\x75\x45\x30\x30\x30 decodes to the six characters , the
      # stand-in's own text, in a document that also has a \' escape.
      text = "schema: libo11y.app-registry/v1\nnamespace: acme\nattributes:\n  " \
             "acme.a: {type: string, sensitivity: internal, cardinality: unbounded, brief: \"\\x5c\\x75\\x45\\x30\\x30\\x30\"}\n  " \
             "acme.b: {type: string, sensitivity: internal, cardinality: unbounded, brief: \"it\\'s \\\\'x\"}\n"

      attributes = Libo11y::Spec::AppRegistry.parse(text).attributes
      expect(attributes.fetch("acme.a").brief).to eq("\\uE000")
      expect(attributes.fetch("acme.b").brief).to eq("it's \\'x")
    end

    it "leaves a backslash and an apostrophe outside a double-quoted scalar as they are" do
      plain = "schema: libo11y.app-registry/v1\nnamespace: acme\nattributes:\n  acme.id:\n    type: string\n    sensitivity: internal\n    " \
              "cardinality: unbounded\n    brief: don\\'t\n"

      expect(Libo11y::Spec::AppRegistry.parse(plain).attributes.fetch("acme.id").brief).to eq("don\\'t")
      expect(kind(plain.sub("don\\'t") { "'it\\'s'" })).to eq("syntax")
      expect(kind(plain.sub("brief: don\\'t\n") { "brief: |\n      it\\'s\n" })).to eq("ok")
    end

    it "reports a syntax error of the first document before everything else" do
      expect(kind("schema: \"a \\/ b\"\nsurprise: 1\n---\nb: 1\n")).to eq("syntax")
    end

    it "decodes deeply nested YAML << merge chains iteratively without overflowing the stack" do
      depth = 2_500
      text = "schema: libo11y.app-registry/v1\nnamespace: acme\nattributes:\n  acme.a: " \
             "#{"{<<: " * depth}{type: string, sensitivity: internal, cardinality: unbounded}#{"}" * depth}\n"
      reg = Libo11y::Spec::AppRegistry.parse(text)
      expect(reg.attributes.fetch("acme.a").type).to eq("string")
      expect(reg.attributes.fetch("acme.a").sensitivity).to eq("internal")
    end
  end
end
