import { Link, useParams } from 'react-router-dom';
import { BenchRanking } from '../features/debates/BenchRanking';
import { DebateRow } from '../features/debates/DebateRow';
import { POSITIONS } from '../types/domain';
import { prettyDate, youtubeEmbed } from '../lib/debates';
import { isMockDataSource } from '../services/debateRepository';
import { useLibraryData } from '../lib/useLibraryData';

export default function DebateDetail() {
  const { id } = useParams();
  const { debates, speakers, adjudications, loading, error } = useLibraryData();
  const debate = debates.find((item) => item.id === id);
  const names = new Map(speakers.map((speaker) => [speaker.id, speaker.canonical_name]));

  if (loading) return <div className="wrap page-header"><div className="empty" role="status">Loading debate record…</div></div>;
  if (error) return <div className="wrap page-header"><div className="error" role="alert">{error}</div></div>;
  if (!debate) return <div className="wrap page-header"><div className="empty"><h2>Debate not found</h2><p>No debate matches this record ID.</p><Link className="text-link" to="/explore?video=all">Return to explore ↗</Link></div></div>;

  const embed = debate.video ? youtubeEmbed(debate.video_url) : undefined;
  const chairAssignment = adjudications.find((assignment) => assignment.debate_id === debate.id && assignment.role === 'CHAIR');
  const chairName = chairAssignment
    ? speakers.find((person) => person.id === chairAssignment.person_id)?.canonical_name ?? 'Name not recorded'
    : debate.chair;
  const related = debates.filter((candidate) => candidate.id !== debate.id && candidate.participants.some((part) => debate.participants.some((ownPart) => ownPart.speaker_id === part.speaker_id)));
  const byPosition = new Map(POSITIONS.map((position) => [position, debate.participants.filter((part) => part.position === position)]));
  const unknownPositions = debate.participants.filter((part) => part.position === null);

  return <div className="wrap">
    <header className="page-header"><div className="eyebrow">Debate record · {prettyDate(debate.date)}{isMockDataSource ? ' · Demo data' : ''}</div><h1 className="page-title">The round</h1><p className="page-intro">{debate.language ?? 'Language not recorded'} · {debate.format ?? 'Format not recorded'}{chairName && <> · Chaired by {chairAssignment ? <Link to={`/speakers/${chairAssignment.person_id}`}>{chairName}</Link> : chairName}</>}</p><Link className="text-link" to="/explore?video=all">← All debates</Link></header>
    <section className="detail-grid">
      <div><h2 className="detail-motion">{debate.motion ?? 'Motion not recorded'}</h2>{debate.slide && <p className="page-intro">Slide · {debate.slide}</p>}
        <section aria-labelledby="ranking-title" className="detail-section"><div className="section-head"><div><div className="eyebrow">Team result</div><h2 id="ranking-title">Bench ranking</h2></div></div><BenchRanking debate={debate}/></section>
        <section aria-labelledby="speakers-title" className="detail-section"><div className="section-head"><div><div className="eyebrow">Individual results</div><h2 id="speakers-title">Speakers in the room</h2></div></div><div className="participants">{POSITIONS.map((position) => {
          const rows = byPosition.get(position) ?? [];
          return rows.length ? rows.map((part) => <div className="participant" key={part.id}><span><span className="position-tag">{position}</span><Link to={`/speakers/${part.speaker_id}`}>{names.get(part.speaker_id) ?? 'Unknown speaker'}</Link></span><span>{part.speaker_points === null ? <span className="missing-score">Not recorded</span> : part.speaker_points.toFixed(1)}</span></div>) : <div className="participant participant-empty" key={position}><span><span className="position-tag">{position}</span><span>Not recorded</span></span><span className="missing-score">No participation</span></div>;
        })}{unknownPositions.map((part) => <div className="participant participant-empty" key={part.id}><span><span className="position-tag">?</span><Link to={`/speakers/${part.speaker_id}`}>{names.get(part.speaker_id) ?? 'Unknown speaker'}</Link></span><span>{part.speaker_points === null ? <span className="missing-score">Not recorded</span> : part.speaker_points.toFixed(1)}</span></div>)}</div><p className="demo-note">Speaker points are individual scores, separate from bench ranking. Missing scores are not zero.</p></section>
      </div>
      <aside className="recording-panel"><div className="eyebrow">Recording</div>{embed ? <><iframe className="video-frame" src={embed} title={`Debate recording: ${debate.motion ?? 'debate'}`} allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; web-share" allowFullScreen/><a className="text-link" href={debate.video_url ?? undefined} target="_blank" rel="noreferrer">Open associated YouTube recording ↗</a></> : <div className="video-placeholder"><div className="video-placeholder-mark">DL</div><h3>No recording attached</h3><p>No associated YouTube recording is available for this debate.</p></div>}{isMockDataSource && <p className="demo-note">Demo debate record · invented fixture.</p>}</aside>
    </section>
    {related.length > 0 && <section className="section related-section"><div className="section-head"><div><div className="eyebrow">Shared speakers</div><h2>Related debates</h2></div></div><div className="debate-list">{related.map((item) => <DebateRow key={item.id} debate={item} speakers={speakers}/>)}</div></section>}
  </div>;
}
