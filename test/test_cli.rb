# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "stringio"
require "tmpdir"

class TestCLI < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @previous = Dir.pwd
    Dir.chdir(@dir)
    File.write("good.md", "Answer the question using {{ docs }}.\n")
    File.write("bad.prompt", "TODO: finish\n<example>\nBe concise.\nBe very thorough.\n")
  end

  def teardown
    Dir.chdir(@previous)
    FileUtils.remove_entry(@dir)
  end

  def run_cli(*args, stdin: "")
    out = StringIO.new
    err = StringIO.new
    code = Promptlint::CLI.new(out: out, err: err, stdin: StringIO.new(stdin)).run(args)
    [code, out.string, err.string]
  end

  def test_clean_file
    code, out, = run_cli("good.md")
    assert_equal 0, code
    assert_equal "1 prompt checked (about 10 tokens): no problems found\n", out
  end

  def test_problems_and_exit_codes
    code, out, = run_cli("bad.prompt")
    assert_equal 1, code
    assert_equal <<~OUT, out
      bad.prompt:1:1: error [placeholder] leftover placeholder: TODO
      bad.prompt:2:1: error [unclosed-tag] <example> is never closed (if it is a placeholder, fill it in)
      bad.prompt:4:1: warning [conflicting-length] asks for a short answer (line 3) and for a detailed one (line 4): say which matters more, or when each applies
      1 prompt checked (about 14 tokens): 2 errors, 1 warning, 0 notes
    OUT
    assert_equal 0, run_cli("bad.prompt", "--disable", "placeholder,unclosed-tag").first, "warnings alone pass"
    assert_equal 1, run_cli("bad.prompt", "--disable", "placeholder,unclosed-tag", "--strict").first
  end

  def test_quiet_prints_errors_only
    _, out, = run_cli("-q", "bad.prompt", "good.md")
    assert_equal 2, out.lines.size
    assert(out.lines.all? { |l| l.include?(": error ") })
  end

  def test_json
    code, out, = run_cli("--format", "json", "good.md", "bad.prompt")
    assert_equal 1, code
    data = JSON.parse(out)
    assert_equal({ "files" => 2, "tokens" => 24, "errors" => 2, "warnings" => 1, "notes" => 0 }, data["summary"])
    assert_equal %w[docs], data["files"][0]["variables"]
    assert_equal({ "rule" => "placeholder", "severity" => "error", "line" => 1, "column" => 1, "message" => "leftover placeholder: TODO" },
                 data["files"][1]["findings"][0])
  end

  def test_github_annotations
    File.write("a,b:c.md", "100% sure TODO")
    _, out, = run_cli("-f", "github", "a,b:c.md")
    assert_equal "::error file=a%2Cb%3Ac.md,line=1,col=11,title=promptlint placeholder::leftover placeholder: TODO\n", out
  end

  def test_standard_input_and_variables
    code, out, = run_cli("--vars", "name", "--rendered", "-", stdin: "Hi {{ name }}")
    assert_equal 1, code
    assert_match "-:1:4: error [unfilled-variable] name was never filled in", out
    assert_equal 0, run_cli("--syntax", "none", "-", stdin: "Hi {name}").first
  end

  def test_folders
    FileUtils.mkdir_p(%w[prompts/sub node_modules/x prompts/.hidden])
    File.write("prompts/sub/one.j2", "TODO")
    File.write("prompts/two.txt", "fine text here")
    File.write("prompts/image.png", "TODO")
    File.write("prompts/.hidden/three.md", "TODO")
    File.write("node_modules/x/four.md", "TODO")
    _, out, = run_cli("-f", "json", "prompts", "prompts/two.txt")
    assert_equal %w[prompts/sub/one.j2 prompts/two.txt], JSON.parse(out)["files"].map { |f| f["path"] }
    code, _, err = run_cli("node_modules/x/four.md")
    assert_equal 1, code, "a file named directly is always checked"
    assert_empty err
  end

  def test_settings_file
    File.write(".promptlint.json", JSON.generate("disable" => ["placeholder"], "severity" => { "unclosed-tag" => "warning" }, "vars" => []))
    code, out, = run_cli("bad.prompt")
    assert_equal 0, code
    assert_match "warning [unclosed-tag]", out
    refute_match "[placeholder]", out
    _, out, = run_cli("good.md")
    assert_match "undefined-variable", out
    File.write("other.json", JSON.generate("max_tokens" => 5))
    assert_match "too-long", run_cli("--config", "other.json", "good.md")[1]
  end

  def test_usage_errors
    [
      [[], "give one or more prompt files"],
      [%w[missing.md], "no such file or folder: missing.md"],
      [%w[--disable nope good.md], "unknown rule: nope"],
      [%w[--format xml good.md], "invalid argument: --format xml"],
      [%w[--config none.json good.md], "no settings file at none.json"],
    ].each do |args, message|
      code, _, err = run_cli(*args)
      assert_equal 2, code, args.inspect
      assert_includes err, message
    end
    FileUtils.mkdir_p("empty")
    assert_includes run_cli("empty")[2], "no prompt files in empty"
    File.write(".promptlint.json", '{"colour": 1}')
    assert_includes run_cli("good.md")[2], "does not know: colour"
    File.write(".promptlint.json", "{oops")
    assert_includes run_cli("good.md")[2], "is not valid JSON"
    File.write(".promptlint.json", '{"severity": {"shouting": "loud"}}')
    assert_includes run_cli("good.md")[2], "severity for shouting must be"
  end

  def test_help_version_and_rules
    assert_equal [0, "promptlint #{Promptlint::VERSION}\n"], run_cli("--version").first(2)
    assert_match "Usage: promptlint", run_cli("--help")[1]
    rules = run_cli("--list-rules")[1]
    assert_equal Promptlint::RULES.size, rules.lines.size
    assert_match(/^unclosed-tag +error +/, rules)
  end
end
