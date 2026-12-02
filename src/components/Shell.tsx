import { useEffect, useState } from 'react';
import { Link, NavLink, useLocation } from 'react-router-dom';
import { Menu } from 'lucide-react';

export function Shell({ children }: { children: React.ReactNode }) {
  const [open, setOpen] = useState(false);
  const location = useLocation();
  useEffect(() => setOpen(false), [location.pathname, location.search]);

  return <>
    <header className="topbar"><div className="wrap nav">
      <Link className="brand" to="/"><span className="brand-mark">DL</span> Debate Library</Link>
      <button className="mobile-toggle" aria-label="Toggle navigation" aria-expanded={open} aria-controls="primary-navigation" onClick={() => setOpen((value) => !value)}><Menu size={20}/></button>
      <nav id="primary-navigation" className={`navlinks ${open ? 'open' : ''}`} aria-label="Primary navigation">
        <NavLink to="/explore">Explore</NavLink><NavLink to="/speakers">People</NavLink><NavLink to="/analytics">Analytics</NavLink>
      </nav>
      <span className="nav-right">A living record of competitive debate</span>
    </div></header>
    <main>{children}</main>
    <footer className="footer"><div className="wrap footer-inner">
      <div><div className="brand"><span className="brand-mark">DL</span> Debate Library</div><p>Arguments worth revisiting.</p></div>
      <nav className="footer-links" aria-label="Footer navigation"><Link to="/explore">Explore debates</Link><Link to="/speakers">People index</Link><Link to="/analytics">Library analytics</Link></nav>
      <span>Demo library · 2025</span>
    </div></footer>
  </>;
}
