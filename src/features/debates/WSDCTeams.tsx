import { Link } from 'react-router-dom';
import type { Debate, Speaker } from '../../types/domain';

export function WSDCTeams({ debate, speakers }: { debate: Debate; speakers: Speaker[] }) {
  const names = new Map(speakers.map((speaker) => [speaker.id, speaker.canonical_name]));
  const results = new Map(debate.outcomes.map((outcome) => [outcome.sideCode, outcome]));
  const teams = debate.teams.slice().sort((a, b) => {
    const rankA = results.get(a.code)?.placement ?? 99;
    const rankB = results.get(b.code)?.placement ?? 99;
    return rankA - rankB || a.code.localeCompare(b.code);
  });

  if (!teams.length) return <div className="empty">WSDC team positions are not available.</div>;
  return <div className="wsdc-teams">
    {teams.map((team) => {
      const outcome = results.get(team.code);
      return <section className={`wsdc-team ${outcome?.placement === 1 ? 'wsdc-team-winner' : ''}`} key={team.code} aria-label={`${team.name} speakers`}>
        <header className="wsdc-team-header">
          <div><div className="eyebrow">{team.code}</div><h3>{team.name}</h3></div>
          {outcome?.placement === 1 && <span className="winner-label">Winner</span>}
        </header>
        <div className="wsdc-speakers">
          {team.positions.map((position) => {
            const participation = debate.participants.find((part) => part.position === position.code);
            return <div className="wsdc-speaker" key={position.code}>
              <span><span className="position-tag">{position.code}</span>
                {participation ? <Link to={`/speakers/${participation.speaker_id}`}>{names.get(participation.speaker_id) ?? 'Unknown speaker'}</Link> : <span className="missing-score">Name not recorded</span>}
                <small>{position.name}</small>
              </span>
              <strong>{participation?.speaker_points === null || !participation ? <span className="missing-score">Not recorded</span> : participation.speaker_points.toFixed(1)}</strong>
            </div>;
          })}
        </div>
      </section>;
    })}
  </div>;
}
