# frozen_string_literal: true

require_relative "lib/promptlint/version"

Gem::Specification.new do |spec|
  spec.name = "promptlint"
  spec.version = Promptlint::VERSION
  spec.summary = "Lint LLM prompts and prompt templates"
  spec.description = "Finds unclosed tags, leftover placeholders, unfilled or undeclared template variables, hidden characters, " \
                     "leaked API keys and conflicting instructions in prompt files."
  spec.authors = ["zips"]
  spec.license = "MIT"
  spec.homepage = "https://github.com/zips/promptlint"
  spec.files = Dir["lib/**/*.rb", "bin/promptlint", "README.md", "LICENSE"]
  spec.bindir = "bin"
  spec.executables = ["promptlint"]
  spec.required_ruby_version = ">= 3.1"
  spec.metadata = { "rubygems_mfa_required" => "true", "source_code_uri" => spec.homepage }
end
