// Folio v7.2 — gestion de l'équipe (responsable des travaux / ouvriers / sous-traitants)
// verify_jwt = false : l'autorisation est faite ici (jeton utilisateur vérifié + rôle lu en base).
// Les GSM, emails, identifiants et chantiers ne sortent d'ici que pour le responsable.
import { createClient } from 'npm:@supabase/supabase-js@2';

const URL_SB = Deno.env.get('SUPABASE_URL')!;
function cleSecrete(): string {
  try { const k = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}'); if (k && k.default) return k.default; } catch (_) { /* rien */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
}
const admin = createClient(URL_SB, cleSecrete(), { auth: { persistSession: false, autoRefreshToken: false } });

const DOMAINE = 'equipe.folio.invalid';
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...CORS, 'Content-Type': 'application/json' } });

type Role = 'chef' | 'ouvrier' | 'sous_traitant';
type Fiche = { classe: string; metier: string; entreprise: string; gsm: string; email: string; chantiers: string[] };
const FICHE_VIDE: Fiche = { classe: '', metier: '', entreprise: '', gsm: '', email: '', chantiers: [] };
const COLONNES = 'id, nom, identifiant, role, actif, classe, metier, entreprise, gsm, email, chantiers, created_at';

export function slug(n: string): string {
  return String(n || '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase()
    .replace(/[^a-z0-9]+/g, '.').replace(/^\.+|\.+$/g, '').slice(0, 40);
}
export function txt(v: unknown, max: number): string {
  return String(v ?? '').replace(/[\u0000-\u001f\u007f]/g, ' ').trim().replace(/\s+/g, ' ').slice(0, max);
}
async function sha256(t: string): Promise<string> {
  const h = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(t));
  return [...new Uint8Array(h)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

/* Code PIN : 6 à 12 chiffres, et pas un code que tout le monde essaie en premier */
const PIN_FACILES = new Set(['123123', '121212', '112233', '102030', '123321', '654321', '696969', '159753', '147258', '258369', '147852', '010203', '111222', '000111']);
export function verifPin(pin: unknown): string {
  const p = String(pin ?? '').trim();
  if (!/^\d{6,12}$/.test(p)) throw 'Le code PIN doit faire de 6 à 12 chiffres';
  if (/^(\d)\1+$/.test(p)) throw 'Code PIN trop facile (chiffres tous identiques)';
  if ('01234567890123'.includes(p) || '98765432109876'.includes(p)) throw 'Code PIN trop facile (suite de chiffres)';
  if (PIN_FACILES.has(p) || /^(\d\d)\1+$/.test(p) || /^(\d{3})\1+$/.test(p)) throw 'Code PIN trop facile — choisis des chiffres sans motif';
  if (/^(19|20)\d\d$/.test(p.slice(-4)) && p.length === 8 && /^(0[1-9]|[12]\d|3[01])(0[1-9]|1[0-2])/.test(p)) throw 'Évite une date de naissance comme code PIN';
  return p;
}
export function verifNom(nom: unknown): { n: string; ident: string } {
  const n = txt(nom, 60);
  if (n.length < 2) throw 'Nom invalide (2 à 60 caractères)';
  const ident = slug(n);
  if (!ident) throw 'Nom invalide';
  return { n, ident };
}
function verifRole(r: unknown): Role {
  if (r === 'ouvrier' || r === 'sous_traitant') return r;
  throw 'Type de compte invalide';
}

/* Fiche : tout est facultatif, sauf les chantiers d'un sous-traitant */
export function ficheBrute(b: Record<string, unknown>, role: Role): Fiche {
  const gsm = txt(b.gsm, 30);
  if (gsm && !/^[0-9+()./\s-]{6,30}$/.test(gsm)) throw 'GSM invalide (chiffres, espaces, + . / - uniquement)';
  const email = txt(b.email, 120).toLowerCase();
  if (email && !/^[^\s@<>"']+@[^\s@<>"']+\.[^\s@<>"']+$/.test(email)) throw 'Adresse email invalide';
  const f: Fiche = { gsm, email, classe: txt(b.classe, 60), metier: txt(b.metier, 60), entreprise: txt(b.entreprise, 80), chantiers: [] };
  if (role === 'sous_traitant') {
    const liste = Array.isArray(b.chantiers) ? b.chantiers : [];
    f.chantiers = [...new Set(liste.map((x) => txt(x, 60)).filter(Boolean))].slice(0, 50);
    if (!f.chantiers.length) throw 'Coche au moins un chantier pour le sous-traitant';
  }
  return f;
}
async function fiche(b: Record<string, unknown>, role: Role): Promise<Fiche> {
  const f = ficheBrute(b, role);
  if (role === 'sous_traitant') {
    const { data, error } = await admin.from('projets').select('id').in('id', f.chantiers).eq('supprime', false);
    if (error) throw error.message;
    const connus = new Set((data || []).map((r: { id: string }) => r.id));
    const manque = f.chantiers.filter((i) => !connus.has(i));
    if (manque.length) throw 'Chantier pas encore sur le serveur (' + manque.join(', ') + ') — appuie d\'abord sur « Synchroniser »';
  }
  return f;
}

async function chefExiste(): Promise<boolean> {
  const { count, error } = await admin.from('profils').select('id', { count: 'exact', head: true }).eq('role', 'chef');
  if (error) throw error.message;
  return (count || 0) > 0;
}
async function appelant(req: Request) {
  const tok = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '');
  if (!tok) return null;
  const { data, error } = await admin.auth.getUser(tok);
  if (error || !data.user) return null;
  const { data: p } = await admin.from('profils').select('id, role, actif').eq('id', data.user.id).maybeSingle();
  return p && p.actif ? p : null;
}
async function identLibre(ident: string, sauf?: string) {
  let q = admin.from('profils').select('id').eq('identifiant', ident);
  if (sauf) q = q.neq('id', sauf);
  const { data: ex } = await q.maybeSingle();
  if (ex) throw 'Ce nom existe déjà dans l\'équipe — ajoute l\'initiale du nom de famille';
}

async function creer(b: Record<string, unknown>, role: Role) {
  const { n, ident } = verifNom(b.nom);
  const p = verifPin(b.pin);
  const f = role === 'chef' ? { ...FICHE_VIDE } : await fiche(b, role);
  await identLibre(ident);
  const { data, error } = await admin.auth.admin.createUser({
    email: `${ident}@${DOMAINE}`, password: p, email_confirm: true, user_metadata: { nom: n },
  });
  if (error || !data.user) throw (error && error.message) || 'Création du compte impossible';
  const { data: row, error: e2 } = await admin.from('profils').insert({ id: data.user.id, nom: n, identifiant: ident, role, ...f }).select(COLONNES).single();
  if (e2) {
    await admin.auth.admin.deleteUser(data.user.id);
    throw e2.message.includes('profils_un_seul_chef') ? 'Le compte du responsable existe déjà' : e2.message;
  }
  return row;
}

async function modifier(b: Record<string, unknown>) {
  const { data: cible } = await admin.from('profils').select(COLONNES).eq('id', String(b.id || '')).maybeSingle();
  if (!cible) throw 'Membre introuvable';
  const role: Role = cible.role === 'chef' ? 'chef' : verifRole(b.role ?? cible.role);
  const f = await fiche(b, role);
  if (role === 'chef') { f.entreprise = ''; f.chantiers = []; }
  const maj: Record<string, unknown> = { ...f, role };
  if (b.nom !== undefined && txt(b.nom, 60) !== cible.nom) {
    const { n, ident } = verifNom(b.nom);
    if (ident !== cible.identifiant) {
      await identLibre(ident, cible.id);
      const { error } = await admin.auth.admin.updateUserById(cible.id, { email: `${ident}@${DOMAINE}`, email_confirm: true, user_metadata: { nom: n } });
      if (error) throw error.message;
      maj.identifiant = ident;
    }
    maj.nom = n;
  }
  const { data: row, error } = await admin.from('profils').update(maj).eq('id', cible.id).select(COLONNES).single();
  if (error) {
    if (maj.identifiant) await admin.auth.admin.updateUserById(cible.id, { email: `${cible.identifiant}@${DOMAINE}` });
    throw error.message;
  }
  return row;
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'Méthode non autorisée' }, 405);
  try {
    const b = await req.json().catch(() => ({}));
    const a = b && b.action;

    if (a === 'etat') return json({ chef_existe: await chefExiste(), domaine: DOMAINE });

    if (a === 'installer') {
      if (await chefExiste()) return json({ error: 'Le compte du responsable existe déjà — connecte-toi avec ton nom et ton code PIN' }, 409);
      const { data: r } = await admin.from('reglages_serveur').select('valeur').eq('cle', 'code_installation').maybeSingle();
      const code = String(b.code ?? '').replace(/[^0-9]/g, '');
      if (!r || !code || r.valeur !== await sha256(code)) return json({ error: 'Code d\'installation incorrect' }, 403);
      return json({ ok: true, profil: await creer(b, 'chef') });
    }

    const moi = await appelant(req);
    if (!moi) return json({ error: 'Connexion requise' }, 401);
    if (moi.role !== 'chef') return json({ error: 'Réservé au responsable des travaux' }, 403);

    if (a === 'liste') {
      const { data, error } = await admin.from('profils').select(COLONNES).order('role').order('nom');
      if (error) throw error.message;
      return json({ ok: true, membres: data || [] });
    }

    if (a === 'ajouter') return json({ ok: true, profil: await creer(b, verifRole(b.role ?? 'ouvrier')) });

    if (a === 'modifier') return json({ ok: true, profil: await modifier(b) });

    if (a === 'pin') {
      const p = verifPin(b.pin);
      const { data: cible } = await admin.from('profils').select('id').eq('id', String(b.id || '')).maybeSingle();
      if (!cible) return json({ error: 'Membre introuvable' }, 404);
      const { error } = await admin.auth.admin.updateUserById(cible.id, { password: p });
      if (error) throw error.message;
      return json({ ok: true });
    }

    if (a === 'retirer') {
      const { data: cible } = await admin.from('profils').select('id, role').eq('id', String(b.id || '')).maybeSingle();
      if (!cible) return json({ error: 'Membre introuvable' }, 404);
      if (cible.role === 'chef') return json({ error: 'Le compte du responsable ne peut pas être retiré' }, 400);
      const { error } = await admin.auth.admin.deleteUser(cible.id);
      if (error) throw error.message;
      return json({ ok: true });
    }

    return json({ error: 'Action inconnue' }, 400);
  } catch (e) {
    const m = typeof e === 'string' ? e : ((e as Error)?.message || 'Erreur serveur');
    return json({ error: m }, 400);
  }
});
