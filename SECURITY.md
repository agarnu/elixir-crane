# Security

## Reporting a vulnerability

Please do not open a public issue for a vulnerability. Use the repository's private
vulnerability-reporting feature ("Report a vulnerability" under the Security tab). If that is not
available, open an issue that says only that you have a security report and how to reach you.

This is a prototype maintained by one person. There is no guaranteed response time.

## What the design defends, and what it does not

Read `docs/SECURITY-MODEL.md` before you expose an install to anything you do not control. In
short:

- crane runs model-chosen actions (shell commands, file writes, scripts) inside its own
  container. The container, not the model's good behaviour, is the boundary: non-root, no
  capabilities, no route to the network except the gateway.
- The gateway holds your provider keys and forwards only to the providers you configured. It
  also caps calls per day independently of crane's own budget.
- The HTTP API is published on the loopback interface only and every request needs a bearer
  token. It is not designed to be exposed to the internet.
- Text that reaches a model from outside (a message, a file, a tool result) can try to steer it.
  crane limits what a steered job can do (permissions are decided per tool and per channel, and
  fail closed) but does not claim to detect every such attempt.
- crane is not hardened against a malicious operator, a malicious provider, or a hostile local
  user on the same machine.
