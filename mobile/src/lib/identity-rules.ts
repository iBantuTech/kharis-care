// Whose data is on this phone, and what the server's answer to "is this
// person still active?" means (Task 14b).
//
// "Not active" signs a carer out, so it needs a clear answer from our own
// server. Everything else means "could not be checked": keep going with the
// copy on this phone, or finish online when there is none.
//
// Pure: no network, no storage, no logging.
// Tested in mobile/tests/identity-rules.test.ts.

// Ids only: never a name or an email.
export type Identity = {
  userId: string;
  membershipId: string;
  agencyId: string;
};

type Fields = Record<string, unknown>;

const isText = (value: unknown): value is string => typeof value === 'string' && value !== '';

function asFields(value: unknown): Fields {
  return typeof value === 'object' && value !== null ? (value as Fields) : {};
}

// --- The copy on this phone ---------------------------------------------------

export type SavedIdentity =
  | { kind: 'none' }
  // Something is there, or could be: never treat the phone as empty.
  | { kind: 'unreadable' }
  | { kind: 'found'; identity: Identity };

// raw: the text in secure storage. null: nothing is saved. That does not prove
// that the phone is empty (identity.ts, makeRoomFor).
export function readIdentityCopy(raw: string | null): SavedIdentity {
  if (raw === null) return { kind: 'none' };
  try {
    const { userId, membershipId, agencyId } = asFields(JSON.parse(raw));
    if (isText(userId) && isText(membershipId) && isText(agencyId)) {
      return { kind: 'found', identity: { userId, membershipId, agencyId } };
    }
  } catch {
    // Not JSON.
  }
  return { kind: 'unreadable' };
}

// --- The server's answer ------------------------------------------------------

export type MembershipAnswer =
  | { kind: 'active'; identity: Identity }
  | { kind: 'not_active' }
  | { kind: 'not_checked' };

export type MembershipReply = {
  status: number;
  error: unknown;
  data: unknown;
  // The number of rows the server says there are. null: it did not say.
  count: number | null;
};

const NOT_CHECKED: MembershipAnswer = { kind: 'not_checked' };

// The reply to "the memberships of this user", asked with this user's own
// token. The server hides the row of a deactivated member, so "not active"
// usually arrives as an empty list. An empty list alone is not enough: a 404
// with "[]" reaches us as status 200 without an error. So the server's own
// count must say 0 too.
export function sortMembershipReply(userId: string, reply: MembershipReply): MembershipAnswer {
  if (reply.error || reply.status !== 200 || !Array.isArray(reply.data)) return NOT_CHECKED;
  if (reply.data.length === 0) return reply.count === 0 ? { kind: 'not_active' } : NOT_CHECKED;
  // One login has one membership.
  if (reply.data.length > 1) return NOT_CHECKED;
  const row = asFields(reply.data[0]);
  if (row.user_id !== userId || !isText(row.id) || !isText(row.agency_id)) return NOT_CHECKED;
  if (row.status === 'active') {
    return { kind: 'active', identity: { userId, membershipId: row.id, agencyId: row.agency_id } };
  }
  return row.status === 'deactivated' || row.status === 'invited'
    ? { kind: 'not_active' }
    : NOT_CHECKED;
}

export type AfterLookup =
  | { next: 'open'; identity: Identity }
  | { next: 'sign_out' }
  // Signed in, but the app cannot open yet. Clear nothing.
  | { next: 'finish_online' };

// ownCopy: the copy on this phone, only when it is this same user's.
export function afterLookup(answer: MembershipAnswer, ownCopy: Identity | null): AfterLookup {
  if (answer.kind === 'active') return { next: 'open', identity: answer.identity };
  if (answer.kind === 'not_active') return { next: 'sign_out' };
  return ownCopy ? { next: 'open', identity: ownCopy } : { next: 'finish_online' };
}
