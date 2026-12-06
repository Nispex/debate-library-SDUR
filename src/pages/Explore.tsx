import { useEffect, useMemo } from 'react';
import { useSearchParams } from 'react-router-dom';
import { POSITIONS } from '../types/domain';
import { useLibraryData } from '../lib/useLibraryData';
import { sortDebatesByDate, youtubeVideos } from '../lib/debates';
import { isMockDataSource } from '../services/debateRepository';
import { DebateRow } from '../features/debates/DebateRow';

const FILTER_LABELS: Record<string, string> = { q: 'Search', language: 'Language', winner: 'Winning team / bench', position: 'Position', speaker: 'Speaker', from: 'From', to: 'To', video: 'Video' };

export default function Explore() {
  const { debates, speakers, loading, error } = useLibraryData();
  const [params, setParams] = useSearchParams();
  const query = params.get('q') ?? '';
  const video = params.get('video') ?? 'with';
  const winningSides = [...new Set(debates.flatMap((debate) => debate.formatCode === 'WSDC'
    ? debate.outcomes.filter((outcome) => outcome.placement === 1).map((outcome) => outcome.sideCode)
    : debate.first ? [debate.first] : []))].sort();
  const updateParam = (key: string, value: string) => {
    const next = new URLSearchParams(params);
    value ? next.set(key, value) : next.delete(key);
    setParams(next, { replace: true });
  };
  useEffect(() => {
    if (!params.has('video')) {
      const next = new URLSearchParams(params);
      next.set('video', 'with');
      setParams(next, { replace: true });
    }
  }, [params, setParams]);

  const filtered = useMemo(() => debates.filter((debate) => {
    const normalizedQuery = query.trim().toLocaleLowerCase();
    const speakerNames = new Map(speakers.map((speaker) => [speaker.id, (speaker.canonical_name ?? '').toLocaleLowerCase()]));
    const matchesSearch = !normalizedQuery || (debate.motion ?? '').toLocaleLowerCase().includes(normalizedQuery) || debate.participants.some((participation) => speakerNames.get(participation.speaker_id)?.includes(normalizedQuery));
    const matchesSpeaker = !params.get('speaker') || debate.participants.some((participation) => participation.speaker_id === params.get('speaker'));
    const matchesPosition = !params.get('position') || debate.participants.some((participation) => participation.position === params.get('position'));
    const hasValidVideo = youtubeVideos(debate.video_url).length > 0;
    const matchesVideo = video === 'all' || (video === 'with' ? hasValidVideo : !hasValidVideo);
    return matchesSearch && matchesSpeaker && matchesPosition && matchesVideo
      && (!params.get('language') || debate.language === params.get('language'))
      && (!params.get('winner') || (debate.formatCode === 'WSDC'
        ? debate.outcomes.some((outcome) => outcome.placement === 1 && outcome.sideCode === params.get('winner'))
        : debate.first === params.get('winner')))
      && (!params.get('from') || (debate.date !== null && debate.date >= params.get('from')!))
      && (!params.get('to') || (debate.date !== null && debate.date <= params.get('to')!));
  }), [debates, speakers, query, params, video]);
  const sortedFiltered = sortDebatesByDate(filtered, params.get('sort') === 'oldest' ? 'oldest' : 'newest');

  const clearFilters = () => {
    setParams(new URLSearchParams({ video: 'with' }), { replace: true });
  };
  const activeFilters = [...params.entries()].filter(([key, value]) => key !== 'sort' && value && !(key === 'video' && value === 'with'));
  const speakerName = (id: string) => speakers.find((speaker) => speaker.id === id)?.canonical_name ?? 'Unknown speaker';

  return <div className="wrap">
    <header className="page-header"><div className="eyebrow">The archive / 01</div><h1 className="page-title">Explore debates</h1><p className="page-intro">Find a room by motion, voice or result. Filters combine across the shared {isMockDataSource ? 'demo ' : ''}library.</p></header>
    <section className="filter-panel" aria-label="Debate filters">
      <div className="filters">
        <div className="field wide"><label htmlFor="query">Search motion or speaker</label><input id="query" value={query} onChange={(event) => updateParam('q', event.target.value)} placeholder="Try a motion, a name, a phrase…"/></div>
        <div className="field"><label htmlFor="language">Language</label><select id="language" value={params.get('language') ?? ''} onChange={(event) => updateParam('language', event.target.value)}><option value="">Any language</option><option>English</option><option>Spanish</option></select></div>
        <div className="field"><label htmlFor="winner">Winning team / bench</label><select id="winner" value={params.get('winner') ?? ''} onChange={(event) => updateParam('winner', event.target.value)}><option value="">Any / unknown</option>{winningSides.map((value) => <option key={value}>{value}</option>)}</select></div>
        <div className="field"><label htmlFor="position">Speaker position</label><select id="position" value={params.get('position') ?? ''} onChange={(event) => updateParam('position', event.target.value)}><option value="">Any position</option>{POSITIONS.map((position) => <option key={position}>{position}</option>)}</select></div>
        <div className="field"><label htmlFor="speaker">Speaker</label><select id="speaker" value={params.get('speaker') ?? ''} onChange={(event) => updateParam('speaker', event.target.value)}><option value="">Any speaker</option>{speakers.slice().sort((a, b) => (a.canonical_name ?? '').localeCompare(b.canonical_name ?? '')).map((speaker) => <option key={speaker.id} value={speaker.id}>{speaker.canonical_name ?? 'Name not recorded'}</option>)}</select></div>
        <div className="field"><label htmlFor="video">Video</label><select id="video" value={video} onChange={(event) => updateParam('video', event.target.value)}><option value="with">With video</option><option value="all">All debates</option><option value="without">Without video</option></select></div>
        <div className="field"><label htmlFor="from">From</label><input id="from" type="date" value={params.get('from') ?? ''} onChange={(event) => updateParam('from', event.target.value)}/></div>
        <div className="field"><label htmlFor="to">To</label><input id="to" type="date" value={params.get('to') ?? ''} onChange={(event) => updateParam('to', event.target.value)}/></div>
      </div>
      <div className="filter-bottom"><span aria-live="polite">{loading ? 'Loading debates…' : `${filtered.length} ${filtered.length === 1 ? 'debate' : 'debates'} found`}</span><div className="filter-actions"><label className="sr-only" htmlFor="sort">Sort debates</label><select id="sort" className="sort" value={params.get('sort') ?? 'newest'} onChange={(event) => updateParam('sort', event.target.value)}><option value="newest">Newest first</option><option value="oldest">Oldest first</option></select><button className="btn ghost" onClick={clearFilters}>Clear filters</button></div></div>
      {activeFilters.length > 0 && <div className="active-chips" aria-label="Active filters">{activeFilters.map(([key, value]) => <span key={key} className="active-chip">{FILTER_LABELS[key] ?? key}: {key === 'speaker' ? speakerName(value) : value}</span>)}</div>}
    </section>
    {error ? <div className="error" role="alert">{error}</div> : loading ? <div className="empty" role="status">Loading {isMockDataSource ? 'the demo ' : 'the '}library…</div> : <div className="debate-list">{sortedFiltered.length ? sortedFiltered.map((debate) => <DebateRow key={debate.id} debate={debate} speakers={speakers}/>) : <div className="empty"><strong>No debates found</strong><p>{video === 'with' && isMockDataSource ? 'No demo recordings are attached yet. Choose “All debates” to search the full library.' : video === 'with' ? 'No debates with recordings match these filters. Choose “All debates” to search the full library.' : 'Try broadening your search or removing some filters.'}</p><button className="btn ghost" onClick={clearFilters}>Reset to debates with video</button></div>}</div>}
  </div>;
}
