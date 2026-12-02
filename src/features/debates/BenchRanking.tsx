import type { Bench, Debate } from '../../types/domain';
import { RANKS } from '../../types/domain';

export function BenchRanking({ debate }: { debate: Debate }) {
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
