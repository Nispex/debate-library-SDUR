import { useEffect, useState } from 'react';
import { debateRepository } from '../services/debateRepository';
import type { Adjudication, Debate, Participation, Speaker } from '../types/domain';

export function useLibraryData() {
  const [debates, setDebates] = useState<Debate[]>([]);
  const [speakers, setSpeakers] = useState<Speaker[]>([]);
  const [participations, setParticipations] = useState<Participation[]>([]);
  const [adjudications, setAdjudications] = useState<Adjudication[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let active = true;
    Promise.all([
      debateRepository.listDebates(),
      debateRepository.listSpeakers(),
      debateRepository.listParticipations(),
      debateRepository.listAdjudications(),
    ]).then(([debateRows, speakerRows, participationRows, adjudicationRows]) => {
      if (!active) return;
      const peopleById = new Map(speakerRows.map((speaker) => [speaker.id, speaker]));
      [...participationRows.map((participation) => participation.speaker_id), ...adjudicationRows.map((adjudication) => adjudication.person_id)].forEach((id) => {
        if (!peopleById.has(id)) peopleById.set(id, { id, canonical_name: null, avatar_url: null, country_code: null, institution: null });
      });
      setDebates(debateRows);
      setSpeakers([...peopleById.values()]);
      setParticipations(participationRows);
      setAdjudications(adjudicationRows);
      setError(null);
    }).catch((error: unknown) => {
      if (active) setError(error instanceof Error ? error.message : 'The library data could not be loaded. Please try again.');
    }).finally(() => {
      if (active) setLoading(false);
    });
    return () => { active = false; };
  }, []);

  return { debates, speakers, participations, adjudications, loading, error };
}
