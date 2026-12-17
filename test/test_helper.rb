# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "promptlint"
require "minitest/autorun"

module LintHelpers
  def lint(text, **settings)
    options = Promptlint::Options.default
    settings.each { |key, value| options[key] = value }
    Promptlint::Linter.new(options).lint(text)
  end

  # [rule, line, column] for each finding, for compact assertions.
  def found(text, **settings)
    lint(text, **settings).findings.map { |f| [f.rule, f.line, f.column] }
  end

  def rules(text, **settings)
    lint(text, **settings).findings.map(&:rule)
  end
end
