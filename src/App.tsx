import { lazy, Suspense } from 'react';
import { Route, Routes } from 'react-router-dom';
import { Shell } from './components/Shell';
import Home from './pages/Home';
import Explore from './pages/Explore';
import DebateDetail from './pages/DebateDetail';
import Speakers, { SpeakerProfile } from './pages/Speakers';
import NotFound from './pages/NotFound';
const Analytics = lazy(() => import('./pages/Analytics'));

export default function App() {
  return <Shell><Routes>
    <Route path="/" element={<Home/>}/>
    <Route path="/explore" element={<Explore/>}/>
    <Route path="/debates/:id" element={<DebateDetail/>}/>
    <Route path="/speakers" element={<Speakers/>}/>
    <Route path="/speakers/:id" element={<SpeakerProfile/>}/>
    <Route path="/analytics" element={<Suspense fallback={<div className="wrap page-header"><div className="empty" role="status">Loading analytics…</div></div>}><Analytics/></Suspense>}/>
    <Route path="*" element={<NotFound/>}/>
  </Routes></Shell>;
}
