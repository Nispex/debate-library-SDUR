import type { Adjudication, Bench, Debate, Language, Participation, Position, Speaker } from '../types/domain';
// DEMO ONLY: invented fixtures. They are not historical debate records or a connected data source.
type RawParticipation = { person_id: string; display_name: string; position: Position; speaker_points: number | null };
type RawDebate = { id: string; date: string; motion?: string; slide?: string; language?: Language; format?: string; first?: Bench; second?: Bench; third?: Bench; fourth?: Bench; video: boolean; video_url?: string; participants: RawParticipation[] };
const debateFixtures: RawDebate[] = [
 {id:'d-001',date:'2025-11-14',slide:'This House would require social media platforms to provide chronological feeds by default.',motion:'This House would require social media platforms to provide chronological feeds by default.',language:'English',format:'British Parliamentary',first:'AG',second:'AO',third:'BG',fourth:'BO',video:false,participants:[{person_id:'p-01',display_name:'Maya Chen',position:'PM',speaker_points:78.5},{person_id:'p-02',display_name:'Luca Fernández',position:'LO',speaker_points:76},{person_id:'p-03',display_name:'Amina Okafor',position:'MG',speaker_points:77},{person_id:'p-04',display_name:'Noah Patel',position:'MO',speaker_points:null},{person_id:'p-05',display_name:'Sofia Reyes',position:'VPM',speaker_points:77.5},{person_id:'p-06',display_name:'Theo Williams',position:'VLO',speaker_points:75.5},{person_id:'p-07',display_name:'Jules Martin',position:'GW',speaker_points:76.5},{person_id:'p-08',display_name:'Iris Kim',position:'OW',speaker_points:null}]},
 {id:'d-002',date:'2025-10-28',slide:'Should cities make public transit free at the point of use?',motion:'This House would make public transit free at the point of use.',language:'English',format:'British Parliamentary',first:'BG',second:'AG',third:'AO',fourth:'BO',video:false,participants:[{person_id:'p-03',display_name:'Amina Okafor',position:'PM',speaker_points:79},{person_id:'p-09',display_name:'Eli Brooks',position:'LO',speaker_points:78},{person_id:'p-10',display_name:'Priya Shah',position:'MG',speaker_points:77},{person_id:'p-11',display_name:'Omar Haddad',position:'MO',speaker_points:76},{person_id:'p-12',display_name:'Carmen Díaz',position:'VPM',speaker_points:78},{person_id:'p-13',display_name:'Sam Wilson',position:'VLO',speaker_points:77},{person_id:'p-14',display_name:'Nia Johnson',position:'GW',speaker_points:79},{person_id:'p-15',display_name:'Ravi Mehta',position:'OW',speaker_points:75.5}]},
 {id:'d-003',date:'2025-09-06',motion:'This House regrets the rise of unpaid internships.',language:'Spanish',format:'British Parliamentary',first:'AO',second:'BO',third:'AG',fourth:'BG',video:false,participants:[{person_id:'p-16',display_name:'Lucía Moreno',position:'PM',speaker_points:77},{person_id:'p-02',display_name:'Luca Fernández',position:'LO',speaker_points:null},{person_id:'p-17',display_name:'Diego Silva',position:'MG',speaker_points:76},{person_id:'p-18',display_name:'Elena Cruz',position:'MO',speaker_points:78}]},
 {id:'d-004',date:'2025-07-19',motion:'This House believes that museums should return artifacts acquired during colonial rule.',language:'English',format:'British Parliamentary',first:'AG',second:'AO',third:'BG',fourth:'BO',video:false,participants:[{person_id:'p-01',display_name:'Maya Chen',position:'PM',speaker_points:null},{person_id:'p-19',display_name:'Ethan Cole',position:'LO',speaker_points:77.5},{person_id:'p-20',display_name:'Zara Ahmed',position:'MG',speaker_points:78.5},{person_id:'p-21',display_name:'Mateo Ruiz',position:'MO',speaker_points:76}]},
 {id:'d-005',date:'2024-12-03',motion:'This House would introduce a four-day working week.',language:'Spanish',format:'British Parliamentary',first:'BG',second:'BO',third:'AG',fourth:'AO',video:false,participants:[{person_id:'p-22',display_name:'Valentina Rojas',position:'PM',speaker_points:79},{person_id:'p-03',display_name:'Amina Okafor',position:'LO',speaker_points:78},{person_id:'p-23',display_name:'Andrés Vega',position:'MG',speaker_points:null},{person_id:'p-24',display_name:'Camila Ortiz',position:'MO',speaker_points:77}]},
 {id:'d-006',date:'2024-08-17',motion:'This House supports a universal basic income.',language:'English',format:'British Parliamentary',video:false,participants:[{person_id:'p-25',display_name:'Grace Park',position:'PM',speaker_points:76},{person_id:'p-26',display_name:'Ben Carter',position:'LO',speaker_points:75.5},{person_id:'p-27',display_name:'Fatima Noor',position:'MG',speaker_points:78},{person_id:'p-28',display_name:'Leo Grant',position:'MO',speaker_points:77}]}
];


// Speaker identity is stored once and keyed by a stable speaker ID. No identity metadata
// is inferred from names; optional metadata stays null until a verified source supplies it.
const rawPeople = new Map<string, string>();
debateFixtures.forEach((debate) => debate.participants.forEach(({ person_id, display_name }) => {
  if (!rawPeople.has(person_id)) rawPeople.set(person_id, display_name);
}));
export const mockSpeakers: Speaker[] = [...rawPeople].map(([id, canonical_name]) => ({
  id,
  canonical_name,
  avatar_url: null,
  country_code: null,
  institution: null,
}));
mockSpeakers.push(
  { id: 'p-29', canonical_name: 'M. Rivera', avatar_url: null, country_code: null, institution: null },
  { id: 'p-30', canonical_name: 'A. Torres', avatar_url: null, country_code: null, institution: null },
  { id: 'p-31', canonical_name: 'Demo person without activity', avatar_url: null, country_code: null, institution: null },
);

// Invented role fixtures demonstrate people who speak, adjudicate, and do both.
export const mockAdjudications: Adjudication[] = [
  { id: 'adj-d001-p29', debate_id: 'd-001', person_id: 'p-29', role: 'CHAIR' },
  { id: 'adj-d002-p30', debate_id: 'd-002', person_id: 'p-30', role: 'CHAIR' },
  { id: 'adj-d003-p03', debate_id: 'd-003', person_id: 'p-03', role: 'CHAIR' },
  { id: 'adj-d004-p03', debate_id: 'd-004', person_id: 'p-03', role: 'TRAINEE' },
  { id: 'adj-d005-p01', debate_id: 'd-005', person_id: 'p-01', role: 'CHAIR' },
  { id: 'adj-d006-p01', debate_id: 'd-006', person_id: 'p-01', role: 'PANEL' },
];
const speakerNameById = new Map(mockSpeakers.map((speaker) => [speaker.id, speaker.canonical_name]));
const chairNameByDebate = new Map(mockAdjudications.filter((item) => item.role === 'CHAIR').map((item) => [item.debate_id, speakerNameById.get(item.person_id) ?? null]));

export const mockParticipations: Participation[] = debateFixtures.flatMap((debate) =>
  debate.participants.map((participant) => ({
    id: `${debate.id}-${participant.person_id}-${participant.position}`,
    debate_id: debate.id,
    speaker_id: participant.person_id,
    position: participant.position,
    positionName: participant.position,
    sideCode: participant.position === 'PM' || participant.position === 'VPM' ? 'AG' : participant.position === 'LO' || participant.position === 'VLO' ? 'AO' : participant.position === 'MG' || participant.position === 'GW' ? 'BG' : 'BO',
    sideName: null,
    speaker_points: participant.speaker_points,
  })),
);

export const mockDebates: Debate[] = debateFixtures.map((debate) => ({
  id: debate.id,
  date: debate.date ?? null,
  motion: debate.motion ?? null,
  slide: debate.slide ?? null,
  language: debate.language ?? null,
  format: debate.format ?? null,
  formatCode: debate.format === 'British Parliamentary' ? 'BP' : null,
  teams: [],
  outcomes: [],
  first: debate.first ?? null,
  second: debate.second ?? null,
  third: debate.third ?? null,
  fourth: debate.fourth ?? null,
  chair: chairNameByDebate.get(debate.id) ?? null,
  video_url: debate.video_url ?? null,
  video: Boolean(debate.video_url),
  participants: mockParticipations.filter((participation) => participation.debate_id === debate.id),
}));
