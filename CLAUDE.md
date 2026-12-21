# CLAUDE.md — dotfiles

GNU Stow + Homebrew macOS dotfiles. Entry points: `bootstrap.sh` (cold start) and `make install`
(homebrew → brew-bundle → omz → stow → local-config). See README for targets.

## Gotchas
- **Secret-read hook blocks Bash commands containing secret-file patterns** (`*.local`,
  `.zshrc.local`, `.gitconfig.local`, `*.pem`, `*.key`) — from `claude/.claude/hooks/block-secret-reads.sh`.
  A `git commit -m`/`gh pr create --body` that merely *mentions* those paths is rejected.
  Workaround: write the message/body to a temp file and use `-F` / `--body-file`.
- **Machine-local config is gitignored**: `~/.config/git/config.user`, `~/.zshrc.local`
  (scaffolded from `.example` by `make local-config`), and private SSH hosts in `~/.ssh/config.local`. Never move corporate/secret values into tracked files.
- **`claude/.claude/settings.json` is a stow symlink the running app writes.** A git clean filter
  (`make git-filters`, `.gitattributes`) strips `model`/`effortLevel`/`modelSettings`/`feedbackSurveyState`
  on `git add`; other app-written keys can still drift — don't sweep that into unrelated commits.
- **`claude` and `rex` are stowed with `--no-folding`** (`~/.config/rex` also holds host IDs, ssh keys and a socket that must never land in the repo): `~/.claude/{skills,agents,commands}` are real dirs.
  In repo = synced; placed directly in `~/.claude/...` = machine-local. Same for
  `~/.claude/CLAUDE.local.md` (imported from the tracked `CLAUDE.md`).

## Conventions
- `make stow` backs up conflicting real files to `~/.dotfiles-backup-<ts>/` (no `--adopt`).
- Recipes must resolve brew via `$(BREW)` + `eval "$$($(BREW) shellenv)"` (PATH isn't set on a fresh Mac).
