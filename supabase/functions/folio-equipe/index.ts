// Folio v7.3 — gestion de l'équipe (responsable des travaux / ouvriers / sous-traitants) + rappels email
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
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type, x-folio-cron',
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

/* ═══ Rappels email (Brevo) ═══ */
const FOLIO_URL = 'https://ramizxhixha-a11y.github.io/journal-travaux-/';
async function reglage(cle: string): Promise<string> {
  const { data } = await admin.from('reglages_serveur').select('valeur').eq('cle', cle).maybeSingle();
  return (data && data.valeur) || '';
}
async function poserReglage(cle: string, valeur: string) {
  const { error } = await admin.from('reglages_serveur').upsert({ cle, valeur });
  if (error) throw error.message;
}
function egal(a: string, b: string): boolean {            // comparaison à temps constant
  if (!a || !b || a.length !== b.length) return false;
  let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}
/* Heure et jour à Bruxelles */
export function bruxelles(d = new Date()) {
  const f = new Intl.DateTimeFormat('fr-BE', { timeZone: 'Europe/Brussels', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', weekday: 'long', hour12: false });
  const p: Record<string, string> = {}; f.formatToParts(d).forEach((x) => { p[x.type] = x.value; });
  const jour = `${p.year}-${p.month}-${p.day}`;
  return { jour, hm: `${p.hour === '24' ? '00' : p.hour}:${p.minute}`, nomJour: p.weekday, jj: `${p.day}/${p.month}` };
}
/* Jours fériés légaux belges */
export function ferie(iso: string): boolean {
  const [y, m, d] = iso.split('-').map(Number);
  const fixes = ['01-01', '05-01', '07-21', '08-15', '11-01', '11-11', '12-25'];
  if (fixes.includes(iso.slice(5))) return true;
  const a = y % 19, b = Math.floor(y / 100), c = y % 100, dd = Math.floor(b / 4), e = b % 4, f = Math.floor((b + 8) / 25),
    g = Math.floor((b - f + 1) / 3), h = (19 * a + b - dd - g + 15) % 30, i = Math.floor(c / 4), k = c % 4,
    l = (32 + 2 * e + 2 * i - h - k) % 7, mm = Math.floor((a + 11 * h + 22 * l) / 451);
  const mois = Math.floor((h + l - 7 * mm + 114) / 31), jour = ((h + l - 7 * mm + 114) % 31) + 1;
  const paques = Date.UTC(y, mois - 1, jour), t = Date.UTC(y, m - 1, d), J = 86400000;
  return [1, 39, 50].some((n) => t === paques + n * J);   // lundi de Pâques, Ascension, lundi de Pentecôte
}
const hm = (v: unknown, def: string) => (/^([01]\d|2[0-3]):[0-5]\d$/.test(String(v || '')) ? String(v) : def);
const escH = (t: string) => String(t).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]!));
async function envoyerEmail(to: string, nomDest: string, sujet: string, texte: string) {
  const cle = await reglage('email_cle'), exp = await reglage('email_expediteur');
  if (!cle || !exp) throw 'Rappels email pas encore configurés (clé Brevo et adresse d\'expéditeur)';
  const html = '<div style="font-family:Arial,sans-serif;font-size:15px;line-height:1.5;color:#1f2d33">'
    + escH(texte).replace(/\n/g, '<br>').replace(escH(FOLIO_URL), `<a href="${FOLIO_URL}">Ouvrir Folio</a>`) + '</div>';
  const r = await fetch('https://api.brevo.com/v3/smtp/email', {
    method: 'POST',
    headers: { 'api-key': cle, 'content-type': 'application/json', accept: 'application/json' },
    body: JSON.stringify({ sender: { name: 'Folio — EEG', email: exp }, to: [{ email: to, name: nomDest }], subject: sujet, textContent: texte, htmlContent: html }),
  });
  if (!r.ok) throw `Brevo ${r.status} : ${(await r.text()).slice(0, 200)}`;
}
async function noter(projet_id: string, jour: string, moment: string, dest: string | null, email: string, statut: string, detail = '') {
  await admin.from('rappels_journal').upsert({ projet_id, jour, moment, destinataire: dest, email, statut, detail: detail.slice(0, 300), a: new Date().toISOString() });
}
async function tickRappels() {
  const B = bruxelles();
  const wd = new Date(B.jour + 'T12:00:00Z').getUTCDay();
  if (wd === 0 || wd === 6 || ferie(B.jour)) return { ok: true, info: 'jour non ouvrable' };
  const { data: projets } = await admin.from('projets').select('id, data').eq('supprime', false);
  const { data: chef } = await admin.from('profils').select('id, nom, email').eq('role', 'chef').maybeSingle();
  const res: string[] = [];
  for (const p of projets || []) {
    const d = (p.data || {}) as Record<string, any>;
    if (['Clôturé', 'Archivé'].includes(d.statut)) continue;
    const r = d.rappels || {};
    if (r.actif === false) continue;
    const designe = (d.remplacements && d.remplacements[B.jour] && d.remplacements[B.jour].id) || (d.chef_equipe && d.chef_equipe.id) || (chef && chef.id);
    if (!designe) continue;
    const { data: dest } = await admin.from('profils').select('id, nom, email, actif').eq('id', designe).maybeSingle();
    if (!dest || !dest.actif) continue;
    const { data: deja } = await admin.from('rappels_journal').select('moment').eq('projet_id', p.id).eq('jour', B.jour);
    const faits = new Set((deja || []).map((x: { moment: string }) => x.moment));
    const chantier = String(d.nom || p.id), signe = (chef && chef.nom) || 'Le responsable des travaux';
    const moments: [string, string][] = [['matin', hm(r.matin, '07:00')], ['soir', hm(r.soir, '14:30')]];
    for (const [moment, heure] of moments) {
      if (faits.has(moment) || B.hm < heure) continue;
      const [h, m] = heure.split(':').map(Number); const [h2, m2] = B.hm.split(':').map(Number);
      if ((h2 * 60 + m2) - (h * 60 + m) > 180) { await noter(p.id, B.jour, moment, dest.id, dest.email || '', 'trop tard'); continue; }
      if (moment === 'soir') {
        const { data: f } = await admin.from('folios').select('id').eq('projet_id', p.id).eq('date_folio', B.jour).eq('supprime', false)
          .or('signe.eq.true,visa_at.not.is.null').limit(1);
        if (f && f.length) { await noter(p.id, B.jour, moment, dest.id, dest.email || '', 'inutile (déjà signé)'); continue; }
      }
      if (!dest.email) { await noter(p.id, B.jour, moment, dest.id, '', 'pas d\'email dans sa fiche'); continue; }
      const prenom = String(dest.nom).split(' ')[0];
      const sujet = moment === 'matin' ? `Folio du ${B.jj} — chantier ${chantier}` : `Folio du ${B.jj} pas encore signé — chantier ${chantier}`;
      const texte = moment === 'matin'
        ? `Bonjour ${prenom},\n\nPetit rappel : c'est toi qui remplis aujourd'hui le journal des travaux du chantier ${chantier}. Pense à le compléter au fil de la journée et à signer ta saisie avant de partir.\n\n${FOLIO_URL}\n\nMerci et bonne journée,\n${signe}\nResponsable des travaux — EEG Techniques Spéciales`
        : `Bonjour ${prenom},\n\nLe folio d'aujourd'hui (${B.jj}) du chantier ${chantier} n'est pas encore signé. Peux-tu le compléter et signer ta saisie avant de quitter le chantier ?\n\n${FOLIO_URL}\n\nMerci beaucoup et bonne soirée,\n${signe}\nResponsable des travaux — EEG Techniques Spéciales`;
      try { await envoyerEmail(dest.email, dest.nom, sujet, texte); await noter(p.id, B.jour, moment, dest.id, dest.email, 'envoyé'); res.push(`${p.id}/${moment}`); }
      catch (e) { await noter(p.id, B.jour, moment, dest.id, dest.email, 'erreur', String(e)); }
    }
  }
  return { ok: true, envoyes: res };
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ error: 'Méthode non autorisée' }, 405);
  try {
    const b = await req.json().catch(() => ({}));
    const a = b && b.action;

    if (a === 'etat') return json({ chef_existe: await chefExiste(), domaine: DOMAINE });

    if (a === 'rappels_tick') {
      const sec = await reglage('cron_secret');
      if (!egal(req.headers.get('x-folio-cron') || '', sec)) return json({ error: 'Non autorisé' }, 403);
      return json(await tickRappels());
    }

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

    if (a === 'rappels_etat') {
      const cle = await reglage('email_cle');
      const { data: der } = await admin.from('rappels_journal').select('projet_id, jour, moment, email, statut, detail, a').order('a', { ascending: false }).limit(12);
      return json({ ok: true, configure: !!cle, cle_fin: cle ? cle.slice(-4) : '', expediteur: await reglage('email_expediteur'), derniers: der || [] });
    }
    if (a === 'rappels_config') {
      const exp = txt(b.expediteur, 120).toLowerCase();
      if (!/^[^\s@<>"']+@[^\s@<>"']+\.[^\s@<>"']+$/.test(exp)) throw 'Adresse d\'expéditeur invalide';
      const cle = String(b.cle ?? '').trim();
      if (cle && !/^xkeysib-[A-Za-z0-9-]{20,200}$/.test(cle)) throw 'Clé Brevo invalide (elle commence par « xkeysib- »)';
      if (!cle && !(await reglage('email_cle'))) throw 'Colle la clé API Brevo';
      if (cle) await poserReglage('email_cle', cle);
      await poserReglage('email_expediteur', exp);
      return json({ ok: true });
    }
    if (a === 'rappels_test') {
      const { data: me } = await admin.from('profils').select('nom, email').eq('id', moi.id).maybeSingle();
      const to = txt(b.email, 120).toLowerCase() || (me && me.email) || '';
      if (!/^[^\s@<>"']+@[^\s@<>"']+\.[^\s@<>"']+$/.test(to)) throw 'Indique ton email dans ta fiche (Équipe → Modifier) pour recevoir le test';
      await envoyerEmail(to, (me && me.nom) || 'Responsable', 'Folio — test des rappels', `Bonjour ${(me && me.nom) || ''},\n\nCeci est un test : les rappels de Folio fonctionnent.\n\n${FOLIO_URL}\n\nFolio — EEG Techniques Spéciales`);
      await noter('test', bruxelles().jour, 'test', moi.id, to, 'envoyé');
      return json({ ok: true, email: to });
    }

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
