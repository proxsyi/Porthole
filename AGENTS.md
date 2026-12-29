# Project instructions

- Follow maintainer coding rules. Keep local dev and release boundaries explicit.
- Porthole is a local development-only native-window bridge. Consumer installations are uncommitted, automatically excluded with Git's local exclude file. Site Foundry is separate, project-owned design source.
- Never bind beyond loopback, capture unapproved windows, grant/request system security permissions automatically, store recordings, collect secrets, or send input to another app. Do not execute browser-provided commands. Validate exact session, host/origin, target identity and authorized scope; fail closed.
- Verify with isolated synthetic fixture only unless the user explicitly approves the exact real target and permissions. No public release or remote creation without permission.
