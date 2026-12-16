# Accessibility

ClipKeep should be usable by everyone who copies and pastes — including
people using a keyboard, VoiceOver, larger text, or reduced-motion settings.
Accessibility is part of done here, not polish for later.

## Goals

- **Keyboard first.** Every action in the panel — search, navigation,
  pinboards, quick paste, settings — should be reachable and operable by
  keyboard alone, with a visible focus indicator.
- **VoiceOver friendly.** Controls carry clear labels, state changes are
  announced, and the panel does not rely on colour or position alone to
  convey meaning.
- **Readable by default.** Text and controls aim for strong contrast in
  both light and dark appearances, and respect system text-size settings
  where macOS allows.
- **Calm motion.** Animations stay subtle and should respect the system's
  Reduce Motion setting.
- **Honest limits.** Where macOS, another app, or a clipboard format limits
  what ClipKeep can expose to assistive technology, that limit is stated
  plainly rather than hidden.

## Known barriers

No formal accessibility audit has been completed yet, so this page does not
claim conformance to a specific standard. Known or suspected barriers will
be listed here as they are found and fixed.

## Reporting a barrier

If something in ClipKeep is hard or impossible to use with your setup,
please open a GitHub issue and include:

- your macOS and ClipKeep versions,
- the assistive technology you use (for example VoiceOver or keyboard only),
- what you were trying to do, and
- what happened instead.

Please do not paste private clipboard contents, credentials, or personal
data into an issue. Accessibility reports are treated as bugs, not feature
requests.
