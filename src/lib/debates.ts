import type { Bench, Debate, Participation, Position } from '../types/domain';

export function prettyDate(value: string | null): string {
  if (!value) return 'Date not recorded';
  const parsed = new Date(`${value}T12:00:00`);
  return Number.isNaN(parsed.getTime()) ? 'Date not recorded' : parsed.toLocaleDateString('en', { year: 'numeric', month: 'short', day: 'numeric' });
}

export function yearOf(debate: Debate): number | null {
  if (!debate.date) return null;
  const date = new Date(`${debate.date}T12:00:00`);
  return Number.isNaN(date.getTime()) ? null : date.getFullYear();
}

/** Unknown dates always sort last, whether dates are ascending or descending. */
export function compareNullableDates(a: string | null, b: string | null, direction: 'newest' | 'oldest' = 'newest'): number {
  if (a === null && b === null) return 0;
  if (a === null) return 1;
  if (b === null) return -1;
  const chronological = a.localeCompare(b);
  return direction === 'oldest' ? chronological : -chronological;
}

export function compareDebateDates(a: Debate, b: Debate, direction: 'newest' | 'oldest' = 'newest'): number {
  return compareNullableDates(a.date, b.date, direction);
}

export function sortDebatesByDate(debates: Debate[], direction: 'newest' | 'oldest' = 'newest'): Debate[] {
  return [...debates].sort((a, b) => compareDebateDates(a, b, direction));
}

export function benchForPosition(position: Position | null): Bench | null {
  if (position === 'PM' || position === 'VPM') return 'AG';
  if (position === 'LO' || position === 'VLO') return 'AO';
  if (position === 'MG' || position === 'GW') return 'BG';
  if (position === 'MO' || position === 'OW') return 'BO';
  return null;
}

export function recordedBenchResult(debate: Debate, position: Position | null): string {
  const bench = benchForPosition(position);
  if (!bench) return 'Bench not recorded';
  const ranking = [debate.first, debate.second, debate.third, debate.fourth];
  const place = ranking.findIndex((recordedBench) => recordedBench === bench);
  return place < 0 ? `${bench} · Result not recorded` : `${bench} · ${['First', 'Second', 'Third', 'Fourth'][place]}`;
}

export const pointsFor = (participations: Participation[]) => participations
  .map(({ speaker_points }) => speaker_points)
  .filter((points): points is number => points !== null);

/** Accept known YouTube URL forms only, so unrelated hosts never become iframes. */
export function youtubeEmbed(url: string | null): string | undefined {
  if (!url) return undefined;
  try {
    const parsed = new URL(url);
    let id: string | null = null;
    if (['youtube.com', 'www.youtube.com', 'm.youtube.com'].includes(parsed.hostname)) {
      id = parsed.pathname === '/watch' ? parsed.searchParams.get('v') : parsed.pathname.startsWith('/embed/') ? parsed.pathname.slice(7) : null;
    } else if (parsed.hostname === 'youtu.be') {
      id = parsed.pathname.slice(1);
    }
    return id && /^[A-Za-z0-9_-]{11}$/.test(id) ? `https://www.youtube-nocookie.com/embed/${id}` : undefined;
  } catch {
    return undefined;
  }
}

/** Split the legacy semicolon encoding, keeping only independently embeddable YouTube URLs. */
export function youtubeVideos(value: string | null): Array<{ url: string; embedUrl: string }> {
  if (!value) return [];
  return value.split(';').map((part) => part.trim()).filter(Boolean).flatMap((url) => {
    const embedUrl = youtubeEmbed(url);
    return embedUrl ? [{ url, embedUrl }] : [];
  });
}

export function flagEmoji(countryCode: string): string {
  if (!/^[a-z]{2}$/i.test(countryCode)) return '';
  return [...countryCode.toUpperCase()].map((letter) => String.fromCodePoint(letter.charCodeAt(0) + 127397)).join('');
}
