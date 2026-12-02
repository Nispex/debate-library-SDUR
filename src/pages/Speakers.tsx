import { useMemo, useState } from 'react';
import { Link, useParams } from 'react-router-dom';
import { useLibraryData } from '../lib/useLibraryData';
import { compareNullableDates, pointsFor, prettyDate, recordedBenchResult, sortDebatesByDate } from '../lib/debates';
import { isMockDataSource } from '../services/debateRepository';
import { SpeakerAvatar, SpeakerIdentityMeta } from '../features/speakers/SpeakerAvatar';
import { PositionDistribution } from '../features/speakers/PositionDistribution';
import type { Adjudication, AdjudicationRole } from '../types/domain';

const ROLE_LABELS: Record<AdjudicationRole, string> = { CHAIR: 'Chair', PANEL: 'Panel', TRAINEE: 'Trainee' };
function roleNames(hasSpeaking: boolean, hasAdjudication: boolean) {
  if (hasSpeaking && hasAdjudication) return 'Speaker · Adjudicator';
  if (hasSpeaking) return 'Speaker';
  if (hasAdjudication) return 'Adjudicator';
  return null;
}

export default function Speakers() {
  const { speakers, participations, adjudications, loading, error } = useLibraryData();
  const [search, setSearch] = useState('');
  const list = useMemo(() => speakers.filter((person) => (person.canonical_name ?? '').toLocaleLowerCase().includes(search.trim().toLocaleLowerCase())).sort((a, b) => (a.canonical_name ?? '').localeCompare(b.canonical_name ?? '')), [speakers, search]);

  return <div className="wrap"><header className="page-header"><div className="eyebrow">The people / 02</div><h1 className="page-title">People</h1><p className="page-intro">One canonical profile for every recorded speaker and adjudicator. Roles and activity counts come from debate records.</p></header>
    <div className="directory-tools"><div className="field"><label htmlFor="speaker-search">Search canonical name</label><input id="speaker-search" value={search} onChange={(event) => setSearch(event.target.value)} placeholder="Search the people directory"/></div><span className="directory-count" aria-live="polite">{loading ? 'Loading people…' : `${list.length} people${isMockDataSource ? ' · demo data' : ''}`}</span></div>
    {error ? <div className="error" role="alert">{error}</div> : loading ? <div className="empty" role="status">Loading people directory…</div> : list.length ? <div className="profile-grid">{list.map((person) => {
      const speakingRecords = participations.filter((part) => part.speaker_id === person.id);
      const judgingRecords = adjudications.filter((assignment) => assignment.person_id === person.id);
      const spokenDebates = new Set(speakingRecords.map((part) => part.debate_id)).size;
      const judgedDebates = new Set(judgingRecords.map((assignment) => assignment.debate_id)).size;
      const roles = roleNames(speakingRecords.length > 0, judgingRecords.length > 0);
      return <Link key={person.id} to={`/speakers/${person.id}`} className="profile speaker-card"><div className="speaker-card-identity"><SpeakerAvatar speaker={person} size="small"/><div><h2>{person.canonical_name ?? 'Name not recorded'}</h2><SpeakerIdentityMeta speaker={person}/></div></div>
        {roles ? <p className="person-roles">{roles}</p> : <p className="person-roles person-no-roles">No recorded activity</p>}
        <div className="person-card-activity">{speakingRecords.length > 0 && <span>{spokenDebates} {spokenDebates === 1 ? 'debate spoken' : 'debates spoken'} · {speakingRecords.length} {speakingRecords.length === 1 ? 'participation' : 'participations'}</span>}{judgingRecords.length > 0 && <span>{judgedDebates} {judgedDebates === 1 ? 'debate judged' : 'debates judged'} · {judgingRecords.length} {judgingRecords.length === 1 ? 'assignment' : 'assignments'} · Chair {judgingRecords.filter((item) => item.role === 'CHAIR').length}</span>}</div>
      </Link>;
    })}</div> : <div className="empty"><strong>No people found</strong><p>Try another canonical name.</p></div>}
    {isMockDataSource && <p className="demo-note">People and activity shown here are invented mock fixtures, not historical records.</p>}
  </div>;
}

export function SpeakerProfile() {
  const { debates, speakers, participations, adjudications, loading, error } = useLibraryData();
  const { id = '' } = useParams();
  const person = speakers.find((entry) => entry.id === id);
  if (loading) return <div className="wrap page-header"><div className="empty" role="status">Loading person profile…</div></div>;
  if (error) return <div className="wrap page-header"><div className="error" role="alert">{error}</div></div>;
  if (!person) return <div className="wrap page-header"><div className="empty"><h2>Person not found</h2><p>No person matches this profile ID.</p><Link className="text-link" to="/speakers">Return to people ↗</Link></div></div>;

  const speakingRecords = participations.filter((part) => part.speaker_id === person.id);
  const adjudicationRecords = adjudications.filter((assignment) => assignment.person_id === person.id);
  const spokenDebateIds = new Set(speakingRecords.map((part) => part.debate_id));
  const judgedDebateIds = new Set(adjudicationRecords.map((assignment) => assignment.debate_id));
  const speakingHistory = sortDebatesByDate(debates.filter((debate) => spokenDebateIds.has(debate.id)));
  const debateById = new Map(debates.map((debate) => [debate.id, debate]));
  const sortedAdjudications = adjudicationRecords.slice().sort((a, b) => compareNullableDates(debateById.get(a.debate_id)?.date ?? null, debateById.get(b.debate_id)?.date ?? null));
  const scores = pointsFor(speakingRecords);
  const average = scores.length ? scores.reduce((sum, score) => sum + score, 0) / scores.length : null;
  const hasSpeaking = speakingRecords.length > 0;
  const hasAdjudication = adjudicationRecords.length > 0;
  const roles = roleNames(hasSpeaking, hasAdjudication);
  const metrics = [
    ...(hasSpeaking ? [{ label: 'Debates spoken', value: spokenDebateIds.size }, { label: 'Speaking participations', value: speakingRecords.length }] : []),
    ...(hasAdjudication ? [{ label: 'Debates judged', value: judgedDebateIds.size }, { label: 'Adjudication assignments', value: adjudicationRecords.length }, { label: 'Chair assignments', value: adjudicationRecords.filter((assignment) => assignment.role === 'CHAIR').length }] : []),
  ];

  return <div className="wrap"><header className="page-header"><Link className="text-link profile-back" to="/speakers">← People directory</Link><div className="speaker-profile-header"><SpeakerAvatar speaker={person}/><div className="speaker-profile-title"><div className="eyebrow">Person profile{isMockDataSource ? ' · demo' : ''}</div><h1 className="page-title">{person.canonical_name ?? 'Name not recorded'}</h1><SpeakerIdentityMeta speaker={person}/>{roles && <span className="person-role-label">{roles}</span>}</div></div></header>
    {metrics.length > 0 ? <div className="speaker-summary" aria-label="Recorded person activity">{metrics.map((metric) => <div key={metric.label}><strong>{metric.value}</strong><span>{metric.label}</span></div>)}</div> : <div className="empty person-inactive">No speaking or adjudication activity is recorded for this person.</div>}

    <section className="profile-section" aria-labelledby="speaking-history-title"><div className="section-head"><div><div className="eyebrow">Speaker activity</div><h2 id="speaking-history-title">Speaking history</h2></div>{hasSpeaking && <span className="sample-label">{speakingRecords.length} participations</span>}</div>
      {hasSpeaking ? <><div className="speaker-score-summary"><div><strong>{new Set(speakingRecords.map((part) => part.position).filter((position) => position !== null)).size}</strong><span>Distinct positions</span></div><div><strong>{average === null ? '—' : average.toFixed(1)}</strong><span>Average available speaker points · {scores.length} scores</span></div></div><h3 className="subsection-title">Position distribution</h3><PositionDistribution participations={speakingRecords}/><h3 className="subsection-title">Debates spoken</h3><div className="profile-history">{speakingHistory.map((debate) => {
        const records = speakingRecords.filter((record) => record.debate_id === debate.id);
        const positionText = records.map((record) => record.position ?? 'Position not recorded').join(', ');
        const recordedScores = records.filter((record) => record.speaker_points !== null).map((record) => `${record.position ?? 'Position'} ${record.speaker_points!.toFixed(1)}`);
        const results = records.map((record) => recordedBenchResult(debate, record.position)).join(' · ');
        return <article className="history-row" key={debate.id}><time dateTime={debate.date ?? undefined}>{prettyDate(debate.date)}</time><div><Link className="history-motion" to={`/debates/${debate.id}`}>{debate.motion ?? 'Motion not recorded'}</Link><div className="row-meta"><span>Position · {positionText}</span><span>Bench · {results || 'Result not recorded'}</span></div></div><span className="history-points">{recordedScores.length ? recordedScores.join(' · ') : 'Score not recorded'}</span></article>;
      })}</div></> : <div className="empty">No speaking activity is recorded for this person.</div>}
    </section>

    <section className="profile-section" aria-labelledby="adjudication-history-title"><div className="section-head"><div><div className="eyebrow">Adjudicator activity</div><h2 id="adjudication-history-title">Adjudication history</h2></div>{hasAdjudication && <span className="sample-label">{adjudicationRecords.length} assignments</span>}</div>
      {hasAdjudication ? <div className="profile-history">{sortedAdjudications.map((assignment: Adjudication) => {
        const debate = debateById.get(assignment.debate_id);
        const motion = debate?.motion ?? (debate ? 'Motion not recorded' : 'Debate record unavailable');
        return <article className="history-row adjudication-history-row" key={assignment.id}><time dateTime={debate?.date ?? undefined}>{prettyDate(debate?.date ?? null)}</time><div>{debate ? <Link className="history-motion" to={`/debates/${debate.id}`}>{motion}</Link> : <span className="history-motion">{motion}</span>}<div className="row-meta"><span>Role · {ROLE_LABELS[assignment.role]}</span></div></div>{assignment.role === 'CHAIR' && <span className="history-points">Chair</span>}</article>;
      })}</div> : <div className="empty">No adjudication activity is recorded for this person.</div>}
    </section>
    {isMockDataSource && <p className="demo-note">Person roles and activity are derived from invented demo participation and adjudication records.</p>}
  </div>;
}
