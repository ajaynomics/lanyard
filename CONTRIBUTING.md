# Contributing

Thanks for helping. Lanyard is small and young, so a few plain rules keep it
that way.

- **Read [AGENTS.md](AGENTS.md) first.** It is the guide for people and coding
  agents alike: setup, conventions, where things live and what not to touch.
- **Write it the Rails way.** Idiomatic Rails, small objects with clear
  names, Hotwire over JavaScript frameworks, and boring code that reads well
  (AGENTS.md, "North star").
- **Open an issue first for anything big:** a feature, a new dependency, a
  change to the data model, or anything about approvals or sign-in. A small
  fix can go straight to a pull request.
- **Keep pull requests small and focused:** one change, with its tests and
  its page in `docs/` if behaviour changes.
- **Run the tests and the linter.** `bin/ci` runs the whole checklist: RuboCop,
  the audits, Brakeman, the Rails and browser tests and a production boot.
  GitHub's CI runs the Rails and browser tests only, so run `bin/ci` yourself.
  A pull request is ready when it passes.
- **AI-assisted contributions are welcome,** on three conditions: you have
  read and run the code you send, you say in the pull request which tools you
  used and for what, and you stand behind the change as your own.
- **Security problems** go to a private security advisory (the repository's
  **Security** tab, **Report a vulnerability**), as [SECURITY.md](SECURITY.md)
  explains, never a public issue.

## How a pull request lands

This repository is an export. Lanyard is developed in a main repository, and
each release is cut from it and published here, so pull requests are never
merged on GitHub. When we accept yours, we apply it to the main repository,
credit you in the release notes and close your pull request with a link to the
change. It ships here in the next release. Discussion and review happen on the
pull request as usual.

No CLA and no sign-off: contributions are under the MIT licence, the same
terms in and out.
