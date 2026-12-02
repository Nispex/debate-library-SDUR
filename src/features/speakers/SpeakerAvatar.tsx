import { UserRound } from 'lucide-react';
import type { Speaker } from '../../types/domain';
import { flagEmoji } from '../../lib/debates';

export function SpeakerAvatar({ speaker, size = 'large' }: { speaker: Speaker; size?: 'large' | 'small' }) {
  const initials = speaker.canonical_name?.split(/\s+/).slice(0, 2).map((part) => part[0]).join('').toUpperCase();
  return <span className={`speaker-avatar speaker-avatar-${size}`} aria-hidden="true">
    {speaker.avatar_url ? <img src={speaker.avatar_url} alt="" /> : initials || <UserRound size={size === 'large' ? 25 : 17} />}
  </span>;
}

export function SpeakerIdentityMeta({ speaker }: { speaker: Speaker }) {
  const flag = speaker.country_code ? flagEmoji(speaker.country_code) : '';
  return <span className="speaker-meta">{flag && <span aria-label={`Country code ${speaker.country_code}`} title={speaker.country_code ?? undefined}>{flag}</span>}{speaker.institution && <span>{speaker.institution}</span>}</span>;
}
