import type { Participation, Position } from '../../types/domain';
import { POSITIONS } from '../../types/domain';

export function PositionDistribution({ participations }: { participations: Participation[] }) {
  const counts = new Map<Position, number>(POSITIONS.map((position) => [position, 0]));
  participations.forEach(({ position }) => { if (position) counts.set(position, (counts.get(position) ?? 0) + 1); });
  const max = Math.max(1, ...counts.values());
  return <div className="position-distribution" aria-label="Debate participations by speaker position">
    {POSITIONS.map((position) => {
      const count = counts.get(position) ?? 0;
      return <div className="position-line" key={position}>
        <span className="position-name">{position}</span>
        <div className="position-track" aria-hidden="true"><span style={{ width: `${(count / max) * 100}%` }} /></div>
        <span className="position-count">{count}</span>
      </div>;
    })}
  </div>;
}
