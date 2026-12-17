# frozen_string_literal: true

require "json"
require "optparse"

module Promptlint
  class UsageError < StandardError; end

  # The promptlint command. run returns the exit code: 0 clean, 1 problems found, 2 usage error.
  class CLI
    EXTENSIONS = %w[.prompt .txt .md .j2 .jinja .jinja2 .mustache .hbs .tmpl .liquid].freeze
    SKIP_DIRS = %w[node_modules vendor __pycache__ venv dist build].freeze
    CONFIG_FILE = ".promptlint.json"
    CONFIG_KEYS = %w[disable severity vars rendered max_tokens syntax extensions].freeze

    def initialize(out: $stdout, err: $stderr, stdin: $stdin)
      @out = out
      @err = err
      @stdin = stdin
    end

    def run(argv)
      flags = { format: "text", strict: false, quiet: false }
      cli = {}
      parser = build_parser(flags, cli)
      begin
        paths = parser.parse(argv)
      rescue OptionParser::ParseError => e
        @err.puts "promptlint: #{e.message} (see promptlint --help)"
        return 2
      end
      return show(parser.to_s) if flags[:help]
      return show("promptlint #{VERSION}") if flags[:version]
      return show(rules_text) if flags[:list]
      raise UsageError, "give one or more prompt files or folders, or - to read standard input (see --help)" if paths.empty?

      settings = load_config(flags[:config]).merge(cli) { |key, a, b| key == "disable" ? a + b : b }
      options = build_options(settings)
      linter = Linter.new(options)
      results = expand(paths, settings["extensions"] || EXTENSIONS).map do |path|
        text = path == "-" ? @stdin.read : File.binread(path)
        linter.lint(text, path: path)
      end
      report(results, flags)
      errors = results.sum { |r| r.count(:error) }
      warnings = results.sum { |r| r.count(:warning) }
      errors.positive? || (flags[:strict] && warnings.positive?) ? 1 : 0
    rescue UsageError => e
      @err.puts "promptlint: #{e.message}"
      2
    end

    private

    def show(text)
      @out.puts text
      0
    end

    def build_parser(flags, cli)
      OptionParser.new do |o|
        o.banner = "Usage: promptlint [options] PATH...\n\n" \
                   "Checks LLM prompts and prompt templates for mistakes. PATH is a file, a folder, or - for standard input.\n\n"
        o.on("-f", "--format FORMAT", %w[text json github], "text (default), json, or github for pull request annotations") { |v| flags[:format] = v }
        o.on("--vars NAMES", Array, "the variables the template is given, comma separated") { |v| cli["vars"] = v }
        o.on("--rendered", "the prompt should have every variable filled in") { cli["rendered"] = true }
        o.on("--max-tokens N", Integer, "warn when a prompt is longer than about N tokens") { |v| cli["max_tokens"] = v }
        o.on("--syntax NAME", SYNTAXES, "variable syntax: auto (default), jinja, python, dollar or none") { |v| cli["syntax"] = v }
        o.on("--disable RULES", Array, "rules to turn off, comma separated") { |v| (cli["disable"] ||= []).concat(v) }
        o.on("--strict", "exit with 1 on warnings too, not only errors") { flags[:strict] = true }
        o.on("-q", "--quiet", "print errors only") { flags[:quiet] = true }
        o.on("-c", "--config FILE", "settings file (default: #{CONFIG_FILE} in this folder, if there is one)") { |v| flags[:config] = v }
        o.on("--list-rules", "list the rules and exit") { flags[:list] = true }
        o.on("-v", "--version", "print the version") { flags[:version] = true }
        o.on("-h", "--help", "show this help") { flags[:help] = true }
      end
    end

    def rules_text
      width = RULES.keys.map(&:size).max
      RULES.map { |name, rule| "#{name.ljust(width)}  #{rule.severity.to_s.ljust(7)}  #{rule.summary}" }.join("\n")
    end

    def load_config(path)
      file = path || (File.exist?(CONFIG_FILE) ? CONFIG_FILE : nil)
      return {} unless file
      raise UsageError, "no settings file at #{file}" unless File.file?(file)

      config = JSON.parse(File.read(file))
      raise UsageError, "#{file} must hold a JSON object" unless config.is_a?(Hash)

      unknown = config.keys - CONFIG_KEYS
      raise UsageError, "#{file} has settings promptlint does not know: #{unknown.join(", ")}" unless unknown.empty?

      config
    rescue JSON::ParserError => e
      raise UsageError, "#{file} is not valid JSON: #{e.message.lines.first.strip}"
    end

    def build_options(settings)
      options = Options.default
      disabled = Array(settings["disable"]).map(&:to_s)
      unknown = disabled.reject { |r| r == "all" || RULES.key?(r) }
      raise UsageError, "unknown rule#{"s" if unknown.size > 1}: #{unknown.join(", ")} (see --list-rules)" unless unknown.empty?

      options.disabled = disabled
      severities = settings["severity"] || {}
      raise UsageError, "severity must map rule names to error, warning, info or off" unless severities.is_a?(Hash)

      severities.each do |rule, level|
        raise UsageError, "unknown rule in severity: #{rule}" unless RULES.key?(rule)
        raise UsageError, "severity for #{rule} must be error, warning, info or off" unless %w[error warning info off].include?(level.to_s)

        options.severities[rule] = level.to_sym
      end
      if settings.key?("vars")
        vars = settings["vars"]
        raise UsageError, "vars must be a list of names" unless vars.is_a?(Array) && vars.all? { |v| v.is_a?(String) }

        options.vars = vars.map(&:strip).reject(&:empty?)
      end
      options.rendered = settings["rendered"] == true
      if (max = settings["max_tokens"])
        raise UsageError, "max_tokens must be a positive whole number" unless max.is_a?(Integer) && max.positive?

        options.max_tokens = max
      end
      syntax = (settings["syntax"] || "auto").to_s
      raise UsageError, "syntax must be one of #{SYNTAXES.join(", ")}" unless SYNTAXES.include?(syntax)

      options.syntax = syntax
      options
    end

    def expand(paths, extensions)
      files = paths.flat_map do |path|
        if path == "-"
          ["-"]
        elsif File.file?(path)
          [path]
        elsif File.directory?(path)
          found = Dir.glob(File.join(path, "**", "*")).sort.select do |file|
            relative = file.delete_prefix(path).split("/")
            File.file?(file) && extensions.include?(File.extname(file).downcase) &&
              relative.none? { |part| part.start_with?(".") || SKIP_DIRS.include?(part) }
          end
          raise UsageError, "no prompt files in #{path} (looked for #{extensions.join(" ")})" if found.empty?

          found
        else
          raise UsageError, "no such file or folder: #{path}"
        end
      end
      files.uniq
    end

    def report(results, flags)
      case flags[:format]
      when "json" then @out.puts JSON.pretty_generate(json_report(results))
      when "github" then github_report(results)
      else text_report(results, flags[:quiet])
      end
    end

    def json_report(results)
      {
        "files" => results.map(&:to_h),
        "summary" => {
          "files" => results.size,
          "tokens" => results.sum(&:tokens),
          "errors" => results.sum { |r| r.count(:error) },
          "warnings" => results.sum { |r| r.count(:warning) },
          "notes" => results.sum { |r| r.count(:info) },
        },
      }
    end

    def text_report(results, quiet)
      results.each do |result|
        result.findings.each do |f|
          next if quiet && f.severity != :error

          label = f.severity == :info ? "note" : f.severity.to_s
          @out.puts "#{result.path}:#{f.line}:#{f.column}: #{label} [#{f.rule}] #{f.message}"
        end
      end
      return if quiet

      errors = results.sum { |r| r.count(:error) }
      warnings = results.sum { |r| r.count(:warning) }
      notes = results.sum { |r| r.count(:info) }
      checked = "#{results.size} prompt#{"s" unless results.size == 1} checked (about #{results.sum(&:tokens)} tokens)"
      if errors + warnings + notes == 0
        @out.puts "#{checked}: no problems found"
      else
        @out.puts "#{checked}: #{plural(errors, "error")}, #{plural(warnings, "warning")}, #{plural(notes, "note")}"
      end
    end

    def plural(count, word)
      "#{count} #{word}#{"s" unless count == 1}"
    end

    def github_report(results)
      results.each do |result|
        result.findings.each do |f|
          level = { error: "error", warning: "warning", info: "notice" }.fetch(f.severity)
          file = escape_property(result.path == "-" ? "stdin" : result.path)
          @out.puts "::#{level} file=#{file},line=#{f.line},col=#{f.column},title=promptlint #{f.rule}::#{escape_data(f.message)}"
        end
      end
    end

    def escape_data(text)
      text.gsub("%", "%25").gsub("\r", "%0D").gsub("\n", "%0A")
    end

    def escape_property(text)
      escape_data(text).gsub(":", "%3A").gsub(",", "%2C")
    end
  end
end
