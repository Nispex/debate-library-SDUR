export type Language = 'Spanish' | 'English';
export type Bench = 'AG' | 'AO' | 'BG' | 'BO';
export type Position = 'PM' | 'VPM' | 'LO' | 'VLO' | 'MG' | 'GW' | 'MO' | 'OW' | 'AFF1' | 'AFF2' | 'AFF3' | 'OPP1' | 'OPP2' | 'OPP3';
export type AdjudicationRole = 'CHAIR' | 'PANEL' | 'TRAINEE';

export interface Speaker {
  id: string;
  canonical_name: string | null;
  avatar_url: string | null;
  country_code: string | null;
  institution: string | null;
}

/** One adjudication assignment for a person in a debate. */
export interface Adjudication {
  id: string;
  debate_id: string;
  person_id: string;
  role: AdjudicationRole;
}

/** One database row per debate and speaking position. */
export interface Participation {
  id: string;
  debate_id: string;
  speaker_id: string;
  position: Position | null;
  positionName: string | null;
  sideCode: string | null;
  sideName: string | null;
  speaker_points: number | null;
}

export interface DebateTeam {
  code: string;
  name: string;
  positions: Array<{ code: string; name: string }>;
}

export interface DebateOutcome {
  sideCode: string;
  sideName: string;
  placement: number | null;
}

export interface Debate {
  id: string;
  date: string | null;
  motion: string | null;
  slide: string | null;
  language: Language | null;
  format: string | null;
  formatCode: string | null;
  teams: DebateTeam[];
  outcomes: DebateOutcome[];
  first: Bench | null;
  second: Bench | null;
  third: Bench | null;
  fourth: Bench | null;
  chair: string | null;
  /** Derived from the presence of video_url; it is never a database column. */
  video: boolean;
  video_url: string | null;
  participants: Participation[];
}

export const POSITIONS: Position[] = ['PM', 'VPM', 'LO', 'VLO', 'MG', 'GW', 'MO', 'OW', 'AFF1', 'AFF2', 'AFF3', 'OPP1', 'OPP2', 'OPP3'];
export const RANKS = ['First', 'Second', 'Third', 'Fourth'] as const;
