# Project instructions

- Keep development and release boundaries explicit. Use focused tests for changed behavior and document verified outcomes accurately.
- Porthole is a local development-only native-window bridge. Consumer installations are uncommitted and automatically excluded using Git's local exclude file. Never ship Porthole in consuming app releases.
- Never bind beyond loopback, capture unapproved windows, automatically grant or request operating-system permissions, store recordings, collect secrets, or send input outside the authorized window. Permission requests must be initiated by the user. Do not execute browser-provided commands. Validate session, Host/Origin, target identity and authorized scope; fail closed.
- Verify using the isolated synthetic fixture unless the user explicitly approves an exact real target and its permissions. No public releases without the maintainer's approval.
