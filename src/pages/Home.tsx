import { useState } from 'react';
import { Link, useNavigate } from 'react-router-dom';
import { useLibraryData } from '../lib/useLibraryData';
import { sortDebatesByDate } from '../lib/debates';
import { isMockDataSource } from '../services/debateRepository';
import { DebateRow } from '../features/debates/DebateRow';

export default function Home() {
  const { debates, speakers, loading, error } = useLibraryData();
  const [query, setQuery] = useState('');
  const [language, setLanguage] = useState('');
  const [bench, setBench] = useState('');
  const navigate = useNavigate();
  const submitSearch = () => {
    const params = new URLSearchParams({ video: 'with' });
    if (query.trim()) params.set('q', query.trim());
    if (language) params.set('language', language);
    if (bench) params.set('winner', bench);
    navigate(`/explore?${params.toString()}`);
  };
  const distinctSpeakers = speakers.length;
  const videos = debates.filter((debate) => debate.video).length;
  const winningSides = [...new Set(debates.flatMap((debate) => debate.formatCode === 'WSDC'
    ? debate.outcomes.filter((outcome) => outcome.placement === 1).map((outcome) => outcome.sideCode)
    : debate.first ? [debate.first] : []))].sort();
  const recentlyAdded = sortDebatesByDate(debates).slice(0, 4);

  return <div className="wrap">
    <section className="hero">
      <div><div className="eyebrow">The record of the room</div><h1>Every argument<br/>has a second life.</h1>
        <div className="searchbox" role="search"><input aria-label="Search motions or people" value={query} onChange={(event) => setQuery(event.target.value)} onKeyDown={(event) => event.key === 'Enter' && submitSearch()} placeholder="Search motions, people, or a phrase…"/><button className="btn" onClick={submitSearch}>Search library →</button></div>
        <div className="quickfilters"><button onClick={() => setLanguage(language === 'English' ? '' : 'English')} className={`chip ${language === 'English' ? 'selected' : ''}`} aria-pressed={language === 'English'}>English</button><button onClick={() => setLanguage(language === 'Spanish' ? '' : 'Spanish')} className={`chip ${language === 'Spanish' ? 'selected' : ''}`} aria-pressed={language === 'Spanish'}>Spanish</button><span className="quick-label">Winning team / bench</span>{winningSides.map((value) => <button key={value} onClick={() => setBench(bench === value ? '' : value)} className={`chip ${bench === value ? 'selected' : ''}`} aria-pressed={bench === value}>{value}</button>)}</div>
      </div>
      <aside className="hero-aside"><p>A searchable archive of competitive debate. Follow ideas across rooms, revisit a winning case, and see who made the argument.</p><Link className="text-link" to="/explore">Enter the library ↗</Link></aside>
    </section>
    <section className="stats" aria-label={isMockDataSource ? "Demo library statistics" : "Library statistics"}><div className="stat"><strong>{loading ? '—' : debates.length.toString().padStart(2, '0')}</strong><span>{isMockDataSource ? 'DEBATES IN THIS DEMO' : 'DEBATES IN THE LIBRARY'}</span></div><div className="stat"><strong>{loading ? '—' : distinctSpeakers}</strong><span>PEOPLE REPRESENTED</span></div><div className="stat"><strong>{loading ? '—' : videos}</strong><span>RECORDINGS AVAILABLE</span></div></section>
    <section className="section"><div className="section-head"><div><div className="eyebrow">Recently added{isMockDataSource ? ' · demo data' : ''}</div><h2>From the archive</h2></div><Link className="text-link" to="/explore">Browse all debates ↗</Link></div>
      {error ? <div className="error" role="alert">{error}</div> : loading ? <div className="empty" role="status">Loading {isMockDataSource ? 'the demo ' : 'the '}library…</div> : <div className="debate-list">{recentlyAdded.map((debate) => <DebateRow key={debate.id} debate={debate} speakers={speakers}/>)}</div>}
    </section>
    <section className="section split"><div className="feature-box"><div className="eyebrow">01 / Explore</div><h3>Find the argument you remember.</h3><p>Search by motion, speaker, language, winning bench or recording availability.</p><Link className="text-link" to="/explore">Explore debates ↗</Link></div><div className="feature-box"><div className="eyebrow">02 / People</div><h3>Follow a person through the room.</h3><p>Follow speaking and adjudication activity across the archive.</p><Link className="text-link" to="/speakers">Browse people ↗</Link></div><div className="feature-box"><div className="eyebrow">03 / Patterns</div><h3>Read the shape of the archive.</h3><p>Explore aggregate patterns with sample sizes and missing data in view.</p><Link className="text-link" to="/analytics">Open analytics ↗</Link></div></section>
    {isMockDataSource && <p className="demo-note">All records and metrics shown here are invented demo data for product preview.</p>}
  </div>;
}
