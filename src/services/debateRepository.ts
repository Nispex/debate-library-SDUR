import { mockAdjudications, mockDebates, mockParticipations, mockSpeakers } from '../data/mockDebates';
import type { Adjudication, Debate, Participation, Speaker } from '../types/domain';
import { resolveDataSource } from '../lib/dataSource';

/** UI-facing data contract shared by every page. */
export interface DebateRepository {
  listDebates(): Promise<Debate[]>;
  getDebateById(id: string): Promise<Debate | undefined>;
  listSpeakers(): Promise<Speaker[]>;
  getSpeakerById(id: string): Promise<Speaker | undefined>;
  listParticipations(): Promise<Participation[]>;
  listAdjudications(): Promise<Adjudication[]>;
}

const mockRepository: DebateRepository = {
  async listDebates() { return mockDebates; },
  async getDebateById(id) { return mockDebates.find((debate) => debate.id === id); },
  async listSpeakers() { return mockSpeakers; },
  async getSpeakerById(id) { return mockSpeakers.find((speaker) => speaker.id === id); },
  async listParticipations() { return mockParticipations; },
  async listAdjudications() { return mockAdjudications; },
};

const configuredSource = import.meta.env.VITE_DATA_SOURCE;
export const currentDataSource = resolveDataSource(configuredSource);
export const isMockDataSource = currentDataSource === 'mock';

let repositoryPromise: Promise<DebateRepository> | undefined;
function getRepository(): Promise<DebateRepository> {
  if (currentDataSource === 'mock') return Promise.resolve(mockRepository);
  if (!repositoryPromise) repositoryPromise = import('./supabaseDebateRepository').then(({ supabaseDebateRepository }) => supabaseDebateRepository);
  return repositoryPromise;
}

/** Source selection is explicit. Supabase errors propagate; they never fall back to fixtures. */
export const debateRepository: DebateRepository = {
  async listDebates() { return (await getRepository()).listDebates(); },
  async getDebateById(id) { return (await getRepository()).getDebateById(id); },
  async listSpeakers() { return (await getRepository()).listSpeakers(); },
  async getSpeakerById(id) { return (await getRepository()).getSpeakerById(id); },
  async listParticipations() { return (await getRepository()).listParticipations(); },
  async listAdjudications() { return (await getRepository()).listAdjudications(); },
};
