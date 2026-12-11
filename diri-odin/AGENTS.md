# Diri Odin instructions

## Anti-slop is mandatory

Everything user-facing made for Diri Odin goes through the anti-slop skill
(`.claude/skills/anti-slop/SKILL.md` at the repo root) before it ships: UI, layout,
icons, motion, settings, empty states, tooltips, error messages, onboarding, docs and
any other copy. Read the whole skill before starting, check the finished work against
it, and fix every smell it names. Every flourish must be motivated.

In practice:

- Say what the user needs, in plain sentence-case words. No implementation details
  (protocols, env var names, library names) unless the user has to type or copy them.
- Remove text that repeats a label, instructions in empty states, and padded adjectives.
- Prefer fewer controls: one entry point, secondary actions on hover or in a menu,
  sections that appear only when they have content, no "(0)" counts.
- No card inside a card, decorative pills, emoji, gradients or glows.
- Check rendered screenshots, not just code, before calling UI work done.
