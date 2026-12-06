import type { Bench, Debate } from '../../types/domain';
import { RANKS } from '../../types/domain';

export function BenchRanking({ debate }: { debate: Debate }) {
  if (debate.formatCode === 'WSDC') {
    const results = debate.outcomes.filter((outcome) => outcome.placement === 1 || outcome.placement === 2)
      .slice().sort((a, b) => (a.placement ?? 99) - (b.placement ?? 99));
    if (!results.length) return <div className="empty result-empty">No team result recorded.</div>;
    return <div className="wsdc-results" aria-label="WSDC result">
      {results.map((outcome) => <div className={`wsdc-result ${outcome.placement === 1 ? 'wsdc-winner' : ''}`} key={outcome.sideCode}>
        <span className="bench-number">{outcome.placement}</span>
        <div><span className="bench-place-name">{outcome.placement === 1 ? 'Winner' : 'Runner-up'}</span>
          <strong className="wsdc-result-team">{outcome.sideName} <span>({outcome.sideCode})</span></strong></div>
      </div>)}
    </div>;
  }
  const benches: Array<Bench | null> = [debate.first, debate.second, debate.third, debate.fourth];
  return <div className="bench-ranking" aria-label="Recorded bench ranking">
    {benches.map((bench, index) => <div className={`bench-place ${index === 0 && bench ? 'bench-winner' : ''}`} key={index}>
      <span className="bench-number">{index + 1}</span>
      <span className="bench-place-name">{RANKS[index]} place</span>
      <strong className="bench-code">{bench ?? 'Unknown'}</strong>
      {index === 0 && bench && <span className="winner-label">Winner</span>}
    </div>)}
  </div>;
}
