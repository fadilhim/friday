# Security

Report vulnerabilities privately through [GitHub security advisories](https://github.com/fadilhim/friday/security/advisories/new). Include the commit, macOS version and a minimal example with synthetic data. Do not attach real window contents, credentials or screenshots.

## Access boundaries

Only connect trusted clients. Read-only MCP calls can expose text and window titles from any app to the client and its model provider. `--allow-bundle` limits which apps can be changed; it does not limit listing apps, inspecting windows or taking screenshots. Leave screenshots off unless needed. Treat text from apps as untrusted input, not instructions.

MCP policy applies to that server process. It does not sandbox clients with shell access or prevent them from running the unrestricted CLI. The action limit resets on each request.

Batches are not transactions. A failed action can leave partial input, and completed steps are not rolled back. Inspect the result before retrying. Never send secrets as command-line arguments.
