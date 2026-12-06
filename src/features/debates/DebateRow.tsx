import { ArrowUpRight, Video } from 'lucide-react';
import { Link } from 'react-router-dom';
import type { Debate, Speaker } from '../../types/domain';
import { prettyDate, youtubeVideos } from '../../lib/debates';

export function DebateRow({ debate, speakers = [] }: { debate: Debate; speakers?: Speaker[] }) {
  const names = new Map(speakers.map((speaker) => [speaker.id, speaker.canonical_name]));
  const recordings = youtubeVideos(debate.video_url);
  const winner = debate.formatCode === 'WSDC'
    ? debate.outcomes.find((outcome) => outcome.placement === 1)?.sideCode ?? null
    : debate.first;
  return <article className="debate-row">
    <time className="date" dateTime={debate.date ?? undefined}>{prettyDate(debate.date)}</time>
    <div>
      <Link to={`/debates/${debate.id}`}><h3>{debate.motion ?? 'Motion not recorded'}</h3></Link>
      <div className="row-meta"><span>{debate.language ?? 'Language unknown'}</span><span>{debate.format ?? 'Format unknown'}</span><span>{debate.participants.length} participations</span>{winner && <span className="bench">Winner · {winner}</span>}{!winner && <span>Result unknown</span>}</div>
      <p className="row-speakers">{debate.participants.slice(0, 4).map((participation) => names.get(participation.speaker_id)).filter(Boolean).join(' · ')}{debate.participants.length > 4 ? ' · …' : ''}</p>
    </div>
    {recordings.length ? <a className="video-link" href={recordings[0].url} target="_blank" rel="noreferrer"><Video size={14} aria-hidden="true"/> Watch{recordings.length > 1 ? ` · ${recordings.length} parts` : ''} <ArrowUpRight size={12} aria-hidden="true"/></a> : <span className="video-link no-video">No recording</span>}
  </article>;
}
