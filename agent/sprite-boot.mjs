// How long a Sprite may take to boot, which the bridge gives each platform
// request and its wait for the relay (sprites-bridge.mjs), and a wake's bridge
// little more (computers.mjs, wakeSprite). A first create pulls the agent
// image, which has taken 144 s; a wake from cold storage up to two minutes.
// Ten minutes covers both. Only the tests shorten it, by tuneSpritesBridges
// (computers.mjs), which tells the bridge --boot-ms.
export const SPRITE_BOOT_MS = 600000;
