import { Link } from 'react-router-dom';
export default function NotFound() {
  return <div className="wrap page-header"><div className="eyebrow">Page not found</div><h1 className="page-title">That page isn’t in the library.</h1><p className="page-intro">The address may be incomplete or no longer available.</p><Link className="text-link" to="/">Return to the library home ↗</Link></div>;
}
