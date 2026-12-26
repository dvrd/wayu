#!/usr/bin/env bash
# Run from the repository root. ShellCheck does not parse zsh.
set -euo pipefail
git ls-files -z -- '*.sh' | while IFS= read -r -d '' file; do
  read -r shebang < "$file"
  case $shebang in
    *zsh*) zsh -fn "$file" ;;
    *) shellcheck "$file" ;;
  esac
done

# actionlint checks workflow steps, but composite actions live outside
# .github/workflows. Parse each action step in its own shell context.
ruby -ryaml -ropen3 -e '
  Dir.glob(".github/actions/**/action.{yml,yaml}").each do |file|
    YAML.load_file(file).fetch("runs").fetch("steps", []).each do |step|
      next unless step["run"]
      output, status = Open3.capture2e("shellcheck", "-s", step.fetch("shell"), "-", stdin_data: step["run"])
      abort "#{file}: #{step.fetch("name", "run")}\n#{output}" unless status.success?
    end
  end
'
