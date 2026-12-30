/**
 * Short two-word names for worktrees nobody bothered to name. A small
 * built-in list keeps the daemon free of a naming dependency; uniqueness is
 * handled by the caller.
 */
const ADJECTIVES = [
  'amber',
  'bold',
  'brave',
  'brisk',
  'calm',
  'clever',
  'cosmic',
  'crisp',
  'dusty',
  'eager',
  'fuzzy',
  'gentle',
  'golden',
  'happy',
  'icy',
  'jolly',
  'keen',
  'lively',
  'lucky',
  'mellow',
  'misty',
  'nimble',
  'plucky',
  'proud',
  'quick',
  'quiet',
  'rapid',
  'rusty',
  'shiny',
  'silent',
  'snowy',
  'solid',
  'spry',
  'steady',
  'sunny',
  'swift',
  'tidy',
  'vivid',
  'warm',
  'witty',
] as const;

const NOUNS = [
  'badger',
  'beacon',
  'birch',
  'canyon',
  'cedar',
  'comet',
  'coral',
  'crane',
  'delta',
  'ember',
  'falcon',
  'fern',
  'finch',
  'fjord',
  'gecko',
  'harbor',
  'heron',
  'island',
  'juniper',
  'kestrel',
  'lagoon',
  'lynx',
  'maple',
  'meadow',
  'nebula',
  'orchid',
  'otter',
  'panda',
  'pebble',
  'pine',
  'quartz',
  'raven',
  'reef',
  'river',
  'sparrow',
  'summit',
  'tiger',
  'tundra',
  'willow',
  'wren',
] as const;

function pick(words: readonly string[], random: () => number): string {
  return words[Math.floor(random() * words.length)] ?? words[0] ?? 'workspace';
}

/** For example "brave-otter". Always a valid folder and branch name. */
export function randomWorkspaceName(random: () => number = Math.random): string {
  return `${pick(ADJECTIVES, random)}-${pick(NOUNS, random)}`;
}
