# promptlint

[![CI](https://github.com/zips/promptlint/actions/workflows/ci.yml/badge.svg)](https://github.com/zips/promptlint/actions/workflows/ci.yml)

A linter for LLM prompts and prompt templates. It catches the mistakes that make a model behave oddly without any error message: a tag that is never closed, a `TODO` left in the system prompt, a template variable nobody fills in, invisible characters, an API key pasted into a prompt, and instructions that contradict each other.

Ruby, no dependencies. Works on plain text, Markdown, Jinja, Mustache, Handlebars and Python `.format` templates, and as a GitHub Action that comments on pull requests.

```console
$ promptlint examples/support-agent.md --vars company,documents,question
examples/support-agent.md:1:44: error [placeholder] leftover placeholder: TODO
examples/support-agent.md:5:1: warning [shouting] 7 words in capitals (YOU MUST NEVER MAKE): say why the rule matters instead; heavy emphasis makes models over-apply it
examples/support-agent.md:8:1: warning [conflicting-length] asks for a short answer (line 7) and for a detailed one (line 8): say which matters more, or when each applies
examples/support-agent.md:10:1: warning [conflicting-format] asks for JSON (line 9) and for Markdown, lists or tables (line 10): pick one output format
examples/support-agent.md:11:1: warning [duplicate-line] same as line 4
examples/support-agent.md:13:1: error [unclosed-tag] <documents> is never closed before </instructions>
examples/support-agent.md:18:10: error [placeholder] looks like a placeholder: <customer name>
examples/support-agent.md:18:29: error [undefined-variable] email is not a declared variable (declared: company, documents, question)
1 prompt checked (about 135 tokens): 4 errors, 4 warnings, 0 notes
```

## Install

```bash
git clone https://github.com/zips/promptlint
cd promptlint
gem build promptlint.gemspec && gem install ./promptlint-0.1.0.gem
```

Or run it straight from the clone with `ruby bin/promptlint`, or add it to a Gemfile:

```ruby
gem "promptlint", git: "https://github.com/zips/promptlint"
```

Ruby 3.1 or newer.

## Use

```bash
promptlint prompts/                      # every prompt file in a folder
promptlint system.md --vars user,docs    # the template must use exactly these variables
promptlint --rendered final.txt          # a filled-in prompt: no {{ variables }} may be left
cat prompt.txt | promptlint -            # standard input
promptlint prompts/ --format json        # for scripts
promptlint prompts/ --strict             # fail on warnings too
promptlint --list-rules
```

In a folder it checks `.prompt`, `.txt`, `.md`, `.j2`, `.jinja`, `.jinja2`, `.mustache`, `.hbs`, `.tmpl` and `.liquid` files, skipping hidden folders and `node_modules`. A file named directly is always checked.

It exits with 0 when there are no errors, 1 when there are (or warnings, with `--strict`), and 2 when the command itself is wrong.

## Rules

| Rule | Level | Finds |
| --- | --- | --- |
| `empty` | error | A prompt with no text |
| `placeholder` | error | `TODO`, `TBD`, `FIXME`, lorem ipsum, `[insert name]`, `<customer name>` |
| `unclosed-tag` | error | `<example>` opened and never closed, or closed and never opened |
| `unclosed-fence` | error | A code fence that is never closed, which swallows the rest of the prompt |
| `broken-variable` | error | `{{ }}`, or `{{ name` with no closing braces |
| `hidden-character` | error | Zero-width and text-direction characters, and Unicode tag characters, which can carry hidden instructions. It decodes and shows the hidden text |
| `secret` | error | OpenAI, Anthropic, AWS, GitHub, Slack and Google keys, and private keys |
| `undefined-variable` | error | With `--vars`: a variable the code does not pass in |
| `unused-variable` | warning | With `--vars`: a variable passed in that the prompt never uses |
| `unfilled-variable` | error | With `--rendered`: a variable that was never filled in |
| `conflicting-format` | warning | Asks for JSON and also for Markdown, bullet points or a table |
| `conflicting-length` | warning | Asks to be concise and also to be detailed |
| `shouting` | warning | A line with three or more words in capitals (common acronyms such as JSON and API do not count) |
| `emphasis-overuse` | warning | Four or more of IMPORTANT, CRITICAL, MUST, NEVER, ALWAYS in capitals |
| `duplicate-line` | warning | The same instruction written twice |
| `negative-instructions` | note | Five or more instructions that only say what not to do |
| `too-long` | warning | With `--max-tokens`: a prompt longer than the limit |

Code blocks and `inline code` are left alone by the text rules, so examples in a prompt do not trigger them. Hidden characters and keys are checked everywhere. "Don't use Markdown" does not count as asking for Markdown.

Token counts are estimates (about four characters per token), good for spotting a prompt that has grown too large, not for billing.

## Template variables

promptlint finds the variables a template uses, in any of these forms:

| Syntax | Example |
| --- | --- |
| Jinja | `{{ user.name \| title }}`, `{% for doc in documents %}`, `{% if premium %}` |
| Mustache and Handlebars | `{{name}}`, `{{{raw}}}`, `{{#each items}}`, `{{^empty}}` |
| Python `str.format` | `{question}`, `{price:.2f}`; `{{` and `}}` are literal braces |
| JavaScript and shell | `${name}` |

It picks Jinja when the file has `{{ name }}` or `{% %}` and Python otherwise. Set it with `--syntax jinja|python|dollar|none`. Loop variables, `set` variables and `loop`, `this` or `@index` are not counted as inputs. JSON output lists each file's variables.

Check a template against the code that fills it in with `--vars`, and a finished prompt, for example one taken from your logs, with `--rendered`.

## Settings

Put a `.promptlint.json` in the folder you run it from, or pass `--config FILE`:

```json
{
  "disable": ["negative-instructions"],
  "severity": { "shouting": "info", "duplicate-line": "off" },
  "vars": ["user", "documents", "question"],
  "max_tokens": 6000,
  "syntax": "jinja",
  "extensions": [".prompt", ".md"]
}
```

Command-line options override the file. To turn rules off for one prompt, write `promptlint-disable` and the rule names anywhere in it, for example in a comment:

```jinja
{# promptlint-disable shouting, duplicate-line #}
```

## GitHub Action

Annotates problems on the lines of the pull request and fails the check on errors:

```yaml
name: Prompts
on: pull_request
jobs:
  promptlint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5
      - uses: zips/promptlint@v0.1.0
        with:
          path: prompts
          args: --strict
```

GitHub's Ubuntu runners include Ruby. On other runners, add `ruby/setup-ruby` first.

## From Ruby

```ruby
require "promptlint"

options = Promptlint::Options.default
options.vars = %w[user question]
result = Promptlint::Linter.new(options).lint(File.read("prompts/system.md"), path: "prompts/system.md")
result.findings.each { |f| puts "#{f.line}:#{f.column} #{f.severity} #{f.rule} #{f.message}" }
result.variables # => ["question", "user"]
```

## Limits

- The style and conflict rules read English instructions.
- It checks a prompt's form, not whether the model answers well. Pair it with evaluations for that.
- Tags are checked for balance, not against a schema: any tag name is accepted.

## Develop

```bash
rake test
```

MIT licensed.
