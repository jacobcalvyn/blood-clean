## Summary
Briefly describe what this pull request changes and why.

## Verification Checklist
- [ ] `blood check --all-errors` passes
- [ ] `blood lint` reports `0 lint findings`
- [ ] `blood test` passes
- [ ] `blood test --engine vm --tag verify` passes
- [ ] Safety guardrails (`Dry Run` default, Finder Trash, `src/safety.blood`) remain intact
- [ ] Visual 2x Retina check done (if UI files changed)
- [ ] No personal paths, credentials, certificates, or `dist/` artifacts included
