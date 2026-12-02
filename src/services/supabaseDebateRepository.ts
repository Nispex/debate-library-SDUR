import type { Adjudication, Debate, Participation, Speaker } from '../types/domain';
import { supabase } from '../lib/supabase';
import { mapSupabaseRows, type AdjudicationRow, type DebateRow, type FormatRow, type OutcomeRow, type ParticipationRow, type PersonRow, type PositionRow, type SideRow, type SupabaseRows } from './supabaseTransforms';
import type { DebateRepository } from './debateRepository';

type PublicTable = 'debates' | 'debate_formats' | 'debate_sides' | 'speaking_positions' | 'persons' | 'participations' | 'debate_outcomes' | 'adjudications';
const PAGE_SIZE = 1000;

async function fetchTable<T>(table: PublicTable, columns: string, orderBy: string[]): Promise<T[]> {
  const rows: T[] = [];
  for (let offset = 0; ; offset += PAGE_SIZE) {
    let query = supabase.from(table).select(columns);
    orderBy.forEach((column) => { query = query.order(column, { ascending: true }); });
    const { data, error } = await query.range(offset, offset + PAGE_SIZE - 1);
    if (error) throw new Error(`Supabase query failed for ${table}: ${error.message}`);
    const page = (data ?? []) as unknown as T[];
    rows.push(...page);
    if (page.length < PAGE_SIZE) return rows;
  }
}

async function fetchLibrary() {
  const [debates, formats, sides, positions, persons, participations, outcomes, adjudications] = await Promise.all([
    fetchTable<DebateRow>('debates', 'id,format_id,debate_date,motion,slide,language,video_url', ['id']),
    fetchTable<FormatRow>('debate_formats', 'id,code,name', ['id']),
    fetchTable<SideRow>('debate_sides', 'id,format_id,code,name', ['id']),
    fetchTable<PositionRow>('speaking_positions', 'id,format_id,side_id,code,name', ['id']),
    fetchTable<PersonRow>('persons', 'id,canonical_name,avatar_url,country_code,institution', ['id']),
    fetchTable<ParticipationRow>('participations', 'debate_id,format_id,position_id,person_id,speaker_points', ['debate_id', 'position_id']),
    fetchTable<OutcomeRow>('debate_outcomes', 'debate_id,side_id,placement', ['debate_id', 'side_id']),
    fetchTable<AdjudicationRow>('adjudications', 'id,debate_id,person_id,role', ['debate_id', 'person_id']),
  ]);
  const rows: SupabaseRows = { debates, formats, sides, positions, persons, participations, outcomes, adjudications };
  return mapSupabaseRows(rows);
}

let snapshot: ReturnType<typeof fetchLibrary> | undefined;
function getSnapshot() {
  if (!snapshot) snapshot = fetchLibrary().catch((error: unknown) => { snapshot = undefined; throw error; });
  return snapshot;
}

export const supabaseDebateRepository: DebateRepository = {
  async listDebates(): Promise<Debate[]> { return (await getSnapshot()).debates; },
  async getDebateById(id: string): Promise<Debate | undefined> { return (await getSnapshot()).debates.find((debate) => debate.id === id); },
  async listSpeakers(): Promise<Speaker[]> { return (await getSnapshot()).speakers; },
  async getSpeakerById(id: string): Promise<Speaker | undefined> { return (await getSnapshot()).speakers.find((speaker) => speaker.id === id); },
  async listParticipations(): Promise<Participation[]> { return (await getSnapshot()).participations; },
  async listAdjudications(): Promise<Adjudication[]> { return (await getSnapshot()).adjudications; },
};
