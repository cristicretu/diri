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

## Keeping OS skins zero-maintenance

Diri ships built-in and declarative plugin skins (`src/skin.odin`, `src/skin_plugin.odin`).
New or changed UI should adapt to every skin automatically with no per-skin code:

- Draw new surfaces, controls, inputs, tabs, cards, menus, scrollbars and switches through
  the shared semantic primitives (`draw_surface`, `draw_ff_button`, `draw_ff_text_input`,
  `skin_draw_*`, `skin_*_radius`, `Theme` tokens) instead of hardcoded `draw_rect` colors/radii.
- Never branch on a specific `Skin_Id` (e.g. `== .Mac_OS_X_Aqua`) outside `src/skin.odin`;
  inspect capability fields on `Skin_Spec` (`button_style`, `chrome_material`, `selection_style`, etc.).
- Keep `skin.json` fields additive with safe defaults so UI changes never break existing skin plugins.
