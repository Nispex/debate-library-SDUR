import type { Adjudication, AdjudicationRole, Bench, Debate, DebateOutcome, DebateTeam, Language, Participation, Position, Speaker } from '../types/domain';

export interface DebateRow { id: string; format_id: string; debate_date: string | null; motion: string | null; slide: string | null; language: string | null; video_url: string | null }
export interface FormatRow { id: string; code: string; name: string }
export interface SideRow { id: string; format_id: string; code: string; name: string }
export interface PositionRow { id: string; format_id: string; side_id: string | null; code: string; name: string }
export interface PersonRow { id: string; canonical_name: string; avatar_url: string | null; country_code: string | null; institution: string | null }
export interface ParticipationRow { debate_id: string; format_id: string; position_id: string; person_id: string; speaker_points: number | null }
export interface OutcomeRow { debate_id: string; side_id: string; placement: number | null }
export interface AdjudicationRow { id: string; debate_id: string; person_id: string; role: string }

export interface SupabaseRows {
  debates: DebateRow[];
  formats: FormatRow[];
  sides: SideRow[];
  positions: PositionRow[];
  persons: PersonRow[];
  participations: ParticipationRow[];
  outcomes: OutcomeRow[];
  adjudications: AdjudicationRow[];
}

export interface LibraryData { debates: Debate[]; speakers: Speaker[]; participations: Participation[]; adjudications: Adjudication[] }
const BENCHES: Bench[] = ['AG', 'AO', 'BG', 'BO'];
const POSITIONS: Position[] = ['PM', 'VPM', 'LO', 'VLO', 'MG', 'GW', 'MO', 'OW', 'AFF1', 'AFF2', 'AFF3', 'OPP1', 'OPP2', 'OPP3'];
const ADJUDICATION_ROLES: AdjudicationRole[] = ['CHAIR', 'PANEL', 'TRAINEE'];

export function languageFromDatabase(value: string | null): Language | null {
  if (value === 'es') return 'Spanish';
  if (value === 'en') return 'English';
  return null;
}

export function languageToDatabase(value: Language | null): 'es' | 'en' | null {
  if (value === 'Spanish') return 'es';
  if (value === 'English') return 'en';
  return null;
}

export function positionFromCode(value: string | undefined): Position | null {
  return value && POSITIONS.includes(value as Position) ? value as Position : null;
}

/** Reconstructs canonical entities and joins without assuming optional relations exist. */
export function mapSupabaseRows(rows: SupabaseRows): LibraryData {
  const formatById = new Map(rows.formats.map((format) => [format.id, format]));
  const sideById = new Map(rows.sides.map((side) => [side.id, side]));
  const positionById = new Map(rows.positions.map((position) => [position.id, position]));
  const personById = new Map(rows.persons.map((person) => [person.id, person]));
  const adjudications: Adjudication[] = rows.adjudications.map((row) => {
    if (!ADJUDICATION_ROLES.includes(row.role as AdjudicationRole)) {
      throw new Error(`Unsupported adjudication role "${row.role}" for adjudication ${row.id}.`);
    }
    return { id: row.id, debate_id: row.debate_id, person_id: row.person_id, role: row.role as AdjudicationRole };
  });
  const chairByDebate = new Map<string, string>();
  adjudications.forEach((adjudication) => {
    if (adjudication.role !== 'CHAIR' || chairByDebate.has(adjudication.debate_id)) return;
    const name = personById.get(adjudication.person_id)?.canonical_name;
    if (name) chairByDebate.set(adjudication.debate_id, name);
  });

  const placementsByDebate = new Map<string, Map<number, Bench | null>>();
  const outcomesByDebate = new Map<string, DebateOutcome[]>();
  rows.outcomes.forEach((outcome) => {
    const side = sideById.get(outcome.side_id);
    if (!side) return;
    const recorded = outcomesByDebate.get(outcome.debate_id) ?? [];
    recorded.push({ sideCode: side.code, sideName: side.name, placement: outcome.placement });
    outcomesByDebate.set(outcome.debate_id, recorded);
    if (outcome.placement === null || outcome.placement < 1 || outcome.placement > 4) return;
    const bench = BENCHES.includes(side.code as Bench) ? side.code as Bench : null;
    const placements = placementsByDebate.get(outcome.debate_id) ?? new Map<number, Bench | null>();
    placements.set(outcome.placement, bench);
    placementsByDebate.set(outcome.debate_id, placements);
  });

  const participations: Participation[] = rows.participations.map((row) => ({
    id: `${row.debate_id}:${row.position_id}`,
    debate_id: row.debate_id,
    speaker_id: row.person_id,
    position: positionFromCode(positionById.get(row.position_id)?.code),
    positionName: positionById.get(row.position_id)?.name ?? null,
    sideCode: (() => { const position = positionById.get(row.position_id); return position?.side_id ? sideById.get(position.side_id)?.code ?? null : null; })(),
    sideName: (() => { const position = positionById.get(row.position_id); return position?.side_id ? sideById.get(position.side_id)?.name ?? null : null; })(),
    speaker_points: row.speaker_points,
  }));
  const participationsByDebate = new Map<string, Participation[]>();
  participations.forEach((participation) => {
    const grouped = participationsByDebate.get(participation.debate_id) ?? [];
    grouped.push(participation);
    participationsByDebate.set(participation.debate_id, grouped);
  });

  const debates: Debate[] = rows.debates.map((row) => {
    const placement = placementsByDebate.get(row.id);
    const videoUrl = row.video_url?.trim() || null;
    const format = formatById.get(row.format_id);
    const teams: DebateTeam[] = rows.sides.filter((side) => side.format_id === row.format_id).map((side) => ({
      code: side.code,
      name: side.name,
      positions: rows.positions.filter((position) => position.format_id === row.format_id && position.side_id === side.id)
        .map((position) => ({ code: position.code, name: position.name }))
        .sort((a, b) => a.code.localeCompare(b.code)),
    }));
    return {
      id: row.id,
      date: row.debate_date,
      motion: row.motion,
      slide: row.slide,
      language: languageFromDatabase(row.language),
      format: format?.name ?? null,
      formatCode: format?.code ?? null,
      teams,
      outcomes: outcomesByDebate.get(row.id) ?? [],
      first: placement?.get(1) ?? null,
      second: placement?.get(2) ?? null,
      third: placement?.get(3) ?? null,
      fourth: placement?.get(4) ?? null,
      chair: chairByDebate.get(row.id) ?? null,
      video_url: videoUrl,
      video: videoUrl !== null,
      participants: participationsByDebate.get(row.id) ?? [],
    };
  });

  const speakersById = new Map<string, Speaker>(rows.persons.map((person) => [person.id, {
    id: person.id,
    canonical_name: person.canonical_name,
    avatar_url: person.avatar_url,
    country_code: person.country_code?.trim() || null,
    institution: person.institution,
  }]));
  // Keep activity identities visible even if a related person row is unavailable.
  [...participations.map((participation) => participation.speaker_id), ...adjudications.map((adjudication) => adjudication.person_id)].forEach((id) => {
    if (!speakersById.has(id)) speakersById.set(id, { id, canonical_name: null, avatar_url: null, country_code: null, institution: null });
  });

  return { debates, speakers: [...speakersById.values()], participations, adjudications };
}
