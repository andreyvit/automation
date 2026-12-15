# Background work

- Use events instead of polling whenever possible.
- Skip work when its result is not needed. Start it when needed and stop it as soon as that changes. For example, pause UI updates while their view is hidden or occluded, and stop device work on disconnect.
