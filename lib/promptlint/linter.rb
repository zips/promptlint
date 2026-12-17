# frozen_string_literal: true

require "set"

module Promptlint
  Finding = Struct.new(:rule, :severity, :line, :column, :message) do
    def to_h
      { "rule" => rule, "severity" => severity.to_s, "line" => line, "column" => column, "message" => message }
    end
  end

  Result = Struct.new(:path, :tokens, :variables, :findings) do
    def count(severity)
      findings.count { |f| f.severity == severity }
    end

    def to_h
      {
        "path" => path,
        "tokens" => tokens,
        "variables" => variables,
        "findings" => findings.map(&:to_h),
      }
    end
  end

  Rule = Struct.new(:severity, :summary)

  RULES = {
    "empty" => Rule.new(:error, "The prompt has no text."),
    "placeholder" => Rule.new(:error, "Leftover TODO, TBD, FIXME, lorem ipsum, [insert ...] or <customer name> text."),
    "unclosed-tag" => Rule.new(:error, "An XML-style tag such as <example> is opened and never closed, or closed and never opened."),
    "unclosed-fence" => Rule.new(:error, "A ``` code fence is opened and never closed."),
    "broken-variable" => Rule.new(:error, "A {{ variable }} is empty or is missing a brace."),
    "hidden-character" => Rule.new(:error, "Invisible or text-direction characters, which can hide instructions."),
    "secret" => Rule.new(:error, "Something that looks like an API key, token or private key."),
    "undefined-variable" => Rule.new(:error, "A variable that is not in the declared list (with --vars)."),
    "unused-variable" => Rule.new(:warning, "A declared variable the prompt never uses (with --vars)."),
    "unfilled-variable" => Rule.new(:error, "A template variable left in a prompt that should be filled in (with --rendered)."),
    "conflicting-format" => Rule.new(:warning, "Asks for JSON and also for Markdown, bullet points or a table."),
    "conflicting-length" => Rule.new(:warning, "Asks for a short answer and also for a detailed one."),
    "shouting" => Rule.new(:warning, "A line with three or more words in capitals."),
    "emphasis-overuse" => Rule.new(:warning, "Four or more of IMPORTANT, CRITICAL, MUST, NEVER, ALWAYS in capitals."),
    "duplicate-line" => Rule.new(:warning, "The same instruction written twice."),
    "negative-instructions" => Rule.new(:info, "Five or more instructions that only say what not to do."),
    "too-long" => Rule.new(:warning, "More estimated tokens than --max-tokens."),
  }.freeze

  SEVERITIES = %i[error warning info].freeze
  SYNTAXES = %w[auto jinja python dollar none].freeze

  Options = Struct.new(:vars, :rendered, :max_tokens, :syntax, :disabled, :severities) do
    def self.default
      new(nil, false, nil, "auto", [], {})
    end
  end

  # Checks one prompt. Line and column numbers start at 1; columns count characters.
  class Linter
    MARKERS = /\b(?:TODO|TBD|FIXME|XXX)\b/
    FILLERS = /lorem ipsum|\[(?:insert|add|your|placeholder)\b[^\]\n]*\](?!\()|<(?:insert|your)\b[^<>\n]*>|\b(?:your|insert) (?:text|content|prompt|answer|name) here\b/i
    TAG = %r{<(/?)([A-Za-z][\w.:-]*)((?:\s[^<>\n]*)?)>}
    # Inline HTML that may follow a letter, as in H<sub>2</sub>O.
    INLINE_TAGS = %w[sub sup b i u s em strong small mark code kbd span a abbr del ins q].to_set.freeze
    VOID_TAGS = %w[br hr img input meta link wbr area base col embed source track param].to_set.freeze
    HIDDEN = /[\u00AD\u200B-\u200F\u202A-\u202E\u2060-\u2064\u2066-\u2069\uFEFF\u{E0000}-\u{E007F}]/
    SECRETS = {
      "an OpenAI or Anthropic API key" => /\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}/,
      "an AWS access key" => /\bAKIA[0-9A-Z]{16}\b/,
      "a GitHub token" => /\bgh[pousr]_[A-Za-z0-9]{36,}\b/,
      "a Slack token" => /\bxox[baprs]-[A-Za-z0-9-]{10,}/,
      "a Google API key" => /\bAIza[0-9A-Za-z_-]{35}\b/,
      "a private key" => /-----BEGIN [A-Z ]*PRIVATE KEY-----/,
    }.freeze
    CAPS_WORD = /(?<![\w'])[A-Z][A-Z']*[A-Z](?![\w'])/
    ACRONYMS = %w[
      JSON JSONL API APIS URL URLS URI HTML CSS SQL XML CSV TSV PDF LLM LLMS UTC HTTP HTTPS REST YAML UUID ASCII UTF
      FAQ CEO CTO CFO CLI SDK AWS GCP USA EU UK AI ID IDS PII GDPR HIPAA OK TL DR ISO RFC JWT SSH DNS IP TCP UDP CPU GPU
      RAM SKU KPI ROI SEO README TODO TBD FIXME XXX PR QA UI UX MCP RAG CRM ETA FYI NB PS AM PM US
    ].to_set.freeze
    EMPHASIS = /\b(?:IMPORTANT|CRITICAL|MUST|NEVER|ALWAYS|MANDATORY|REQUIRED|ABSOLUTELY|STRICTLY)\b/
    NEGATION = /\b(?:not|never|no|without|avoid)\b|n['’]t\b/i
    JSON_ASK = /\b(?:respond|reply|answer|output|return|format|write)\w*\b[^.\n]{0,40}?\bjson\b|\bvalid json\b|\bjson (?:only|object|format)\b|\bas json\b/i
    MARKUP_ASK = /\b(?:use|using|with|in|as|format\w*|write|respond|reply|answer)\b[^.\n]{0,25}?\b(?:markdown|bullet(?:ed)?[- ]points?|bullet(?:ed)? lists?|numbered lists?|headings|a table)\b/i
    SHORT_ASK = /\b(?:be|keep (?:it|answers?|responses?|replies))\s+(?:very\s+|extremely\s+)?(?:concise|brief|short|succinct)\b|\bin (?:one|two|a few|1|2) sentences?\b|\bunder \d+ words\b/i
    LONG_ASK = /\bbe\s+(?:very\s+|extremely\s+)?(?:detailed|thorough|comprehensive|exhaustive)\b|\bin (?:great|full) detail\b|\b(?:as )?(?:detailed|thorough) as possible\b|\bat least \d+ words\b/i
    NEGATIVE_START = /\A\s*(?:[-*+]|\d+[.)])?\s*(?:don['’]?t|do not|never|avoid)\b/i
    BUILTINS = %w[loop true false none True False None range super self varargs kwargs this].to_set.freeze

    def initialize(options = Options.default)
      @options = options
    end

    def lint(text, path: "-")
      text = text.dup.force_encoding(Encoding::UTF_8).scrub("\uFFFD").delete_prefix("\uFEFF").gsub("\r\n", "\n")
      @findings = []
      @lines = text.split("\n", -1)
      @variables = {}
      if text.strip.empty?
        add("empty", 1, 1, "the prompt has no text")
      else
        scan_fences
        @prose = @lines.each_with_index.map { |line, i| @code[i] ? "" : line.gsub(/`[^`\n]*`/) { |s| " " * s.size } }
        check_placeholders
        check_tags
        check_hidden
        check_secrets
        collect_variables
        check_variables
        check_shouting
        check_conflicts
        check_duplicates
        check_negatives
      end
      tokens = estimate_tokens(text)
      if @options.max_tokens && tokens > @options.max_tokens
        add("too-long", 1, 1, "about #{tokens} tokens, over the limit of #{@options.max_tokens}")
      end
      Result.new(path, tokens, @variables.keys.sort, finish)
    end

    # About four characters per token for English text; a rough guide, not a tokenizer.
    def estimate_tokens(text)
      (text.size / 4.0).ceil
    end

    private

    def add(rule, line, column, message)
      @findings << Finding.new(rule, RULES.fetch(rule).severity, line, column, message)
    end

    def finish
      disabled = (@options.disabled + inline_disabled).to_set
      found = @findings.reject { |f| disabled.include?("all") || disabled.include?(f.rule) }
      found = found.filter_map do |f|
        severity = @options.severities[f.rule]
        next f unless severity
        next nil if severity == :off

        f.severity = severity
        f
      end
      found.sort_by { |f| [f.line, f.column, f.rule] }
    end

    # promptlint-disable shouting, duplicate-line  (anywhere in the file, for example in a comment)
    def inline_disabled
      @lines.flat_map { |l| l[/promptlint-disable\s+([\w\-, ]+)/, 1].to_s.split(/[\s,]+/) }
            .select { |r| r == "all" || RULES.key?(r) }
    end

    def each_match(line, regex)
      line.scan(regex) { yield Regexp.last_match }
    end

    def scan_fences
      @code = Array.new(@lines.size, false)
      open = nil
      @lines.each_with_index do |line, i|
        if (m = line.match(/\A\s{0,3}(`{3,}|~{3,})/))
          fence = m[1]
          if open.nil?
            open = [fence[0], fence.size, i]
            @code[i] = true
            next
          elsif fence[0] == open[0] && fence.size >= open[1] && line.strip.delete(fence[0]).empty?
            @code[i] = true
            open = nil
            next
          end
        end
        @code[i] = true if open
      end
      add("unclosed-fence", open[2] + 1, 1, "this code fence is never closed") if open
    end

    def check_placeholders
      @prose.each_with_index do |line, i|
        [MARKERS, FILLERS].each do |regex|
          each_match(line, regex) { |m| add("placeholder", i + 1, m.begin(0) + 1, "leftover placeholder: #{m[0]}") }
        end
      end
    end

    def check_tags
      stack = []
      code_like = Set.new
      @prose.each_with_index do |line, i|
        each_match(line, TAG) do |m|
          closing = m[1] == "/"
          name = m[2]
          attrs = m[3].to_s
          column = m.begin(0) + 1
          next if VOID_TAGS.include?(name.downcase) || attrs.end_with?("/") || %w[insert your].include?(name.downcase)

          # After a letter or #, an opening tag is code such as List<String> or #<Object>, not markup.
          if !closing && m.begin(0).positive? && line[m.begin(0) - 1].match?(/[\w#<\\$.]/) && !INLINE_TAGS.include?(name.downcase)
            code_like << name
            next
          end

          if !closing && !attrs.strip.empty? && !attrs.include?("=")
            add("placeholder", i + 1, column, "looks like a placeholder: #{m[0]}")
          elsif closing
            index = stack.rindex { |t| t[0] == name }
            if index.nil?
              next if code_like.include?(name)

              add("unclosed-tag", i + 1, column, "</#{name}> closes a tag that was never opened")
            else
              stack.pop(stack.size - index - 1).each { |t| add("unclosed-tag", t[1], t[2], "<#{t[0]}> is never closed before </#{name}>") }
              stack.pop
            end
          else
            stack << [name, i + 1, column]
          end
        end
      end
      stack.each { |t| add("unclosed-tag", t[1], t[2], "<#{t[0]}> is never closed (if it is a placeholder, fill it in)") }
    end

    def check_hidden
      @lines.each_with_index do |line, i|
        found = line.to_enum(:scan, HIDDEN).map { Regexp.last_match }
        next if found.empty?

        codes = found.map { |m| format("U+%04X", m[0].ord) }.uniq
        message = "#{found.size} invisible character#{"s" unless found.size == 1} (#{codes.join(", ")})"
        hidden = found.map { |m| m[0].ord }.select { |c| c.between?(0xE0020, 0xE007E) }.map { |c| (c - 0xE0000).chr }.join
        message += " hiding the text #{hidden.inspect}" unless hidden.empty?
        add("hidden-character", i + 1, found.first.begin(0) + 1, message)
      end
    end

    def check_secrets
      @lines.each_with_index do |line, i|
        SECRETS.each do |kind, regex|
          each_match(line, regex) do |m|
            add("secret", i + 1, m.begin(0) + 1, "looks like #{kind} (#{m[0][0, 8]}...): keep keys out of prompts")
          end
        end
      end
    end

    # Variables -------------------------------------------------------------

    def syntax
      return @options.syntax unless @options.syntax == "auto"

      jinja = @lines.any? { |l| l.include?("{%") || l.match?(%r{\{\{-?\s*(?:[A-Za-z_#^/&!>@.]|\}\})}) }
      jinja ? "jinja" : "python"
    end

    def collect_variables
      locals = Set.new
      mode = syntax
      @lines.each_with_index do |line, i|
        case mode
        when "jinja" then jinja_line(line, i, locals, check_braces: !(@options.syntax == "auto" && @code[i]))
        when "python" then python_line(@options.syntax == "auto" && @code[i] ? "" : line, i)
        end
        dollar_line(line, i) if mode == "dollar" || (@options.syntax == "auto" && !@code[i])
      end
      locals.each { |name| @variables.delete(name) }
    end

    def use(name, line, column)
      return if name.nil? || BUILTINS.include?(name)

      @variables[name] ||= [line, column]
    end

    def blank(line, regex)
      line.gsub(regex) { |s| " " * s.size }
    end

    def jinja_line(line, i, locals, check_braces: true)
      each_match(line, /\{%-?\s*(.*?)\s*-?%\}/) do |m|
        column = m.begin(0) + 1
        case m[1]
        when /\Afor\s+(\w+)(?:\s*,\s*(\w+))?\s+in\s+([A-Za-z_]\w*)/
          locals << Regexp.last_match(1)
          locals << Regexp.last_match(2) if Regexp.last_match(2)
          use(Regexp.last_match(3), i + 1, column)
        when /\Aset\s+(\w+)\s*=\s*([A-Za-z_]\w*)?/
          locals << Regexp.last_match(1)
          use(Regexp.last_match(2), i + 1, column)
        when /\A(?:el)?if\s+(?:not\s+)?([A-Za-z_]\w*)/
          use(Regexp.last_match(1), i + 1, column)
        end
      end
      rest = blank(blank(line, /\{%.*?%\}/), /\{#.*?#\}/)
      each_match(rest, /\{\{\{?-?(.*?)-?\}?\}\}/) do |m|
        expression = m[1].strip
        column = m.begin(0) + 1
        case expression
        when ""
          add("broken-variable", i + 1, column, "empty #{m[0]}")
        when /\A[#^]\s*(?:each|if|unless|with)\s+([A-Za-z_]\w*)/, /\A[#^&]\s*([A-Za-z_]\w*)/
          use(Regexp.last_match(1), i + 1, column)
        when %r{\A[/!>@.]|\Aelse\b}
          nil
        when /\A([A-Za-z_]\w*)/
          use(Regexp.last_match(1), i + 1, column)
        end
      end
      return unless check_braces

      leftover = blank(rest, /\{\{.*?\}\}/)
      if (at = leftover.index("{{"))
        add("broken-variable", i + 1, at + 1, "{{ is never closed with }}")
      elsif (at = leftover.index("}}")) && !leftover[0...at].include?("{")
        add("broken-variable", i + 1, at + 1, "}} without an opening {{")
      end
    end

    def python_line(line, i)
      each_match(line, /(?<!\{)\{([A-Za-z_]\w*)(?:[!:][^{}\n]*)?\}(?!\})/) { |m| use(m[1], i + 1, m.begin(0) + 1) }
    end

    def dollar_line(line, i)
      each_match(line, /\$\{([A-Za-z_]\w*)\}/) { |m| use(m[1], i + 1, m.begin(0) + 1) }
    end

    def check_variables
      if @options.rendered
        @variables.each { |name, (line, column)| add("unfilled-variable", line, column, "#{name} was never filled in") }
      end
      declared = @options.vars
      return unless declared

      @variables.each do |name, (line, column)|
        next if declared.include?(name)

        list = declared.empty? ? "none" : declared.join(", ")
        add("undefined-variable", line, column, "#{name} is not a declared variable (declared: #{list})")
      end
      (declared - @variables.keys).each { |name| add("unused-variable", 1, 1, "the declared variable #{name} is never used") }
    end

    # Style -----------------------------------------------------------------

    def check_shouting
      emphatic = []
      @prose.each_with_index do |line, i|
        words = line.to_enum(:scan, CAPS_WORD).map { Regexp.last_match }.reject { |m| ACRONYMS.include?(m[0].delete("'")) }
        if words.size >= 3
          shown = words.first(4).map { |m| m[0] }.join(" ")
          add("shouting", i + 1, words.first.begin(0) + 1,
              "#{words.size} words in capitals (#{shown}): say why the rule matters instead; heavy emphasis makes models over-apply it")
        end
        each_match(line, EMPHASIS) { |m| emphatic << [i + 1, m.begin(0) + 1, m[0]] }
      end
      return if emphatic.size < 4

      line, column = emphatic.first
      words = emphatic.map(&:last).uniq.join(", ")
      add("emphasis-overuse", line, column, "#{emphatic.size} emphatic words in capitals (#{words}): when everything is urgent, nothing is")
    end

    def affirmative(regex)
      found = []
      @prose.each_with_index do |line, i|
        each_match(line, regex) do |m|
          before = line[0...m.begin(0)].split(/[.!?;:]/, -1).last.to_s
          found << i + 1 unless before.match?(NEGATION) || m[0].match?(NEGATION)
        end
      end
      found
    end

    def check_conflicts
      [
        ["conflicting-format", JSON_ASK, MARKUP_ASK, "JSON", "Markdown, lists or tables", "pick one output format"],
        ["conflicting-length", SHORT_ASK, LONG_ASK, "a short answer", "a detailed one", "say which matters more, or when each applies"],
      ].each do |rule, first, second, first_name, second_name, advice|
        a = affirmative(first)
        b = affirmative(second)
        next if a.empty? || b.empty?

        add(rule, [a.first, b.first].max, 1,
            "asks for #{first_name} (line #{a.first}) and for #{second_name} (line #{b.first}): #{advice}")
      end
    end

    def check_duplicates
      seen = {}
      @prose.each_with_index do |line, i|
        key = line.strip.sub(/\A(?:[-*+]|\d+[.)])\s+/, "").downcase.gsub(/\s+/, " ")
        next if key.size < 25 || key.scan(/[[:alpha:]]{2,}/).size < 4

        if seen[key]
          add("duplicate-line", i + 1, 1, "same as line #{seen[key]}")
        else
          seen[key] = i + 1
        end
      end
    end

    def check_negatives
      lines = @prose.each_index.select { |i| @prose[i].match?(NEGATIVE_START) }
      return if lines.size < 5

      add("negative-instructions", lines.first + 1, 1,
          "#{lines.size} instructions only say what not to do: also say what to do instead, models follow that more reliably")
    end
  end
end
