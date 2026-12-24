-- 0011: keep every company's records inside that company.
--
-- The admin surface was showing another company's project when its id was typed in: the project
-- page, its checklist and a saving Details form, while the same account's Projects list was empty
-- because only the list was filtered by company. Two separate holes:
--   1. reads: the SELECT policies used public.is_admin(), which is true for an admin of ANY
--      company, so a buyer admin could read any project, draft or not;
--   2. the admin screens trusted the id in the URL and never compared the record's company with
--      the signed-in company, so a readable record was rendered as if it were their own.
-- This migration closes (1) for every table that carries company data. The client guards that
-- close (2) ship in the same change.
--
-- Intent kept on purpose: a contractor still sees public, non-draft opportunities (that is the
-- public tender board), and a contractor still sees a project it was invited to or has applied for.
-- Nothing here widens access. Safe to run more than once: every function is CREATE OR REPLACE and
-- every policy is dropped-if-exists first.

-- ===== helpers (self-contained: only memberships/organizations/applications/project_invites) =====

-- The signed-in user may act for this company: a member of it, or a buyer admin whose company
-- received an application from it, or whose company invited it to one of its projects.
create or replace function public.can_manage_org(_org uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_admin() and (
    public.is_org_member(_org)
    or exists (
      select 1 from public.applications a join public.projects p on p.id = a.project_id
      where a.organization_id = _org and a.status <> 'draft' and public.is_org_member(p.buyer_org_id)
    )
    or exists (
      select 1 from public.project_invites i join public.projects p on p.id = i.project_id
      where i.organization_id = _org and public.is_org_member(p.buyer_org_id)
    )
  )
$$;

-- Readable project: my own company's, or a public non-draft one (tender board), or one my company
-- was invited to or has applied for. No global admin bypass.
create or replace function public.can_read_project(_project uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.projects p where p.id = _project and (
      public.is_org_member(p.buyer_org_id)
      or (p.status <> 'draft' and p.visibility = 'public')
      or exists (select 1 from public.project_invites i where i.project_id = p.id and public.is_org_member(i.organization_id))
      or exists (select 1 from public.applications a where a.project_id = p.id and public.is_org_member(a.organization_id))
    )
  )
$$;

-- Existing callers (submit_application's insert policy, the requirement policies) keep working.
create or replace function public.can_view_project(_project uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.can_read_project(_project)
$$;

-- An application is visible to the contractor that owns it and to the buyer whose project it is.
create or replace function public.can_read_application(_app uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.applications a join public.projects p on p.id = a.project_id
    where a.id = _app and (public.is_org_member(a.organization_id) or public.is_org_member(p.buyer_org_id))
  )
$$;

-- ===== projects and their checklist =====
drop policy if exists "projects: authorised read" on public.projects;
drop policy if exists "projects: buyer admin read" on public.projects;
drop policy if exists "projects: company read" on public.projects;
create policy "projects: company read" on public.projects for select to authenticated using (public.can_read_project(id));

drop policy if exists "projects: admin insert" on public.projects;
drop policy if exists "projects: company insert" on public.projects;
create policy "projects: company insert" on public.projects for insert to authenticated with check (public.is_admin() and public.is_org_member(buyer_org_id));

drop policy if exists "projects: admin update" on public.projects;
drop policy if exists "projects: company update" on public.projects;
create policy "projects: company update" on public.projects for update to authenticated using (public.is_admin() and public.is_org_member(buyer_org_id)) with check (public.is_admin() and public.is_org_member(buyer_org_id));

drop policy if exists "projects: admin delete drafts" on public.projects;
drop policy if exists "projects: company delete drafts" on public.projects;
create policy "projects: company delete drafts" on public.projects for delete to authenticated using (public.is_admin() and public.is_org_member(buyer_org_id) and status = 'draft');

drop policy if exists "req: viewers read" on public.project_requirements;
drop policy if exists "req: viewers read" on public.project_requirements;
create policy "req: viewers read" on public.project_requirements for select to authenticated using (public.can_read_project(project_id));

drop policy if exists "req: admin insert" on public.project_requirements;
drop policy if exists "req: company insert" on public.project_requirements;
create policy "req: company insert" on public.project_requirements for insert to authenticated with check (public.is_admin() and exists (select 1 from public.projects p where p.id = project_id and public.is_org_member(p.buyer_org_id)));

drop policy if exists "req: admin update" on public.project_requirements;
drop policy if exists "req: company update" on public.project_requirements;
create policy "req: company update" on public.project_requirements for update to authenticated using (public.is_admin() and exists (select 1 from public.projects p where p.id = project_id and public.is_org_member(p.buyer_org_id))) with check (public.is_admin() and exists (select 1 from public.projects p where p.id = project_id and public.is_org_member(p.buyer_org_id)));

-- ===== applications =====
drop policy if exists "apps: own or admin read" on public.applications;
drop policy if exists "apps: own or buyer read" on public.applications;
create policy "apps: own or buyer read" on public.applications for select to authenticated using (public.can_read_application(id));

drop policy if exists "apps: own draft insert" on public.applications;
drop policy if exists "apps: own draft insert" on public.applications;
create policy "apps: own draft insert" on public.applications for insert to authenticated with check (public.is_org_member(organization_id) and status = 'draft' and public.can_read_project(project_id));

drop policy if exists "apps: own or admin update" on public.applications;
drop policy if exists "apps: own draft update" on public.applications;
create policy "apps: own draft update" on public.applications for update to authenticated using (public.is_org_member(organization_id)) with check (public.is_org_member(organization_id));

-- ===== document vault, contractor profiles, awards, reviews, audit =====
drop policy if exists "docs: own or admin read" on public.documents;
drop policy if exists "docs: own or buyer read" on public.documents;
create policy "docs: own or buyer read" on public.documents for select to authenticated using (public.is_org_member(organization_id) or public.can_manage_org(organization_id));

drop policy if exists "docs: own or admin update" on public.documents;
drop policy if exists "docs: own or buyer update" on public.documents;
create policy "docs: own or buyer update" on public.documents for update to authenticated using (public.is_org_member(organization_id) or public.can_manage_org(organization_id)) with check (public.is_org_member(organization_id) or public.can_manage_org(organization_id));

drop policy if exists "dv: own or admin read" on public.document_versions;
drop policy if exists "dv: own or buyer read" on public.document_versions;
create policy "dv: own or buyer read" on public.document_versions for select to authenticated using (public.is_org_member(organization_id) or public.can_manage_org(organization_id));

drop policy if exists "cp: own or admin read" on public.contractor_profiles;
drop policy if exists "cp: own or buyer read" on public.contractor_profiles;
create policy "cp: own or buyer read" on public.contractor_profiles for select to authenticated using (public.is_org_member(organization_id) or public.can_manage_org(organization_id));

drop policy if exists "awards: admin or winner read" on public.awards;
drop policy if exists "awards: buyer or winner read" on public.awards;
create policy "awards: buyer or winner read" on public.awards for select to authenticated using (
  exists (select 1 from public.applications a join public.projects p on p.id = a.project_id where a.id = awards.application_id and (public.is_org_member(p.buyer_org_id) or public.is_org_member(a.organization_id)))
);

drop policy if exists "reviews: admin read" on public.reviews;
drop policy if exists "reviews: buyer read" on public.reviews;
create policy "reviews: buyer read" on public.reviews for select to authenticated using (
  exists (select 1 from public.applications a join public.projects p on p.id = a.project_id where a.id = reviews.application_id and public.is_org_member(p.buyer_org_id))
);

drop policy if exists "reviews: admin insert" on public.reviews;
drop policy if exists "reviews: buyer insert" on public.reviews;
create policy "reviews: buyer insert" on public.reviews for insert to authenticated with check (
  reviewer_id = auth.uid() and exists (select 1 from public.applications a join public.projects p on p.id = a.project_id where a.id = reviews.application_id and public.is_org_member(p.buyer_org_id))
);

drop policy if exists "audit: admin read" on public.audit_events;
drop policy if exists "audit: company read" on public.audit_events;
create policy "audit: company read" on public.audit_events for select to authenticated using (public.is_org_member(organization_id) or public.can_manage_org(organization_id));

-- ===== an expired document cannot be verified =====
create or replace function public.documents_guard() returns trigger language plpgsql set search_path = public as $$
begin
  if not public.is_admin() then
    if new.verification is distinct from old.verification or new.verified_by is distinct from old.verified_by then
      raise exception 'Only MySol can verify documents';
    end if;
    if new.expires_at is distinct from old.expires_at or new.current_version is distinct from old.current_version or new.title is distinct from old.title then
      new.verification := 'unverified'; new.verified_by := null; new.verified_at := null;
    end if;
    new.organization_id := old.organization_id;
  else
    if new.verification is distinct from old.verification then
      if new.verification = 'verified' and new.expires_at is not null and new.expires_at < current_date then
        raise exception 'This document has expired. Ask the contractor for a current version before verifying it.';
      end if;
      new.verified_by := auth.uid(); new.verified_at := now();
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- Policies run as the caller, so signed-in users need EXECUTE; anonymous visitors do not.
revoke execute on function public.can_manage_org(uuid) from public, anon;
revoke execute on function public.can_read_project(uuid) from public, anon;
revoke execute on function public.can_read_application(uuid) from public, anon;
grant execute on function public.can_manage_org(uuid) to authenticated;
grant execute on function public.can_read_project(uuid) to authenticated;
grant execute on function public.can_read_application(uuid) to authenticated;

-- ===== 4. Take the test rows out of every public surface =====
-- Two known junk projects, by id. Kept, not deleted, so they can be reopened or removed later.
--   82ca5d8d-8558-43ee-8f4d-f9a0ad095c3f  "QA Test Loader Operator Contract (test account)"
--         (created during a QA walkthrough; awarded, public, so it sat in every contractor's list)
--   0302d677-c0eb-470e-8266-ffb5e7e4ff1a  "Rehearsal draft, delete me" (Kopano workspace; already cancelled)
update public.projects
   set visibility = 'invited', status = 'cancelled'
 where id in ('82ca5d8d-8558-43ee-8f4d-f9a0ad095c3f',
              '0302d677-c0eb-470e-8266-ffb5e7e4ff1a');

-- The same class of junk by wording: any still-public project whose title or summary carries a
-- walkthrough marker is moved to invited. Nothing else is touched and no row is deleted. The
-- NOTICE reports how many rows this moved, so the run leaves a record of what it changed.
do $$
declare n int;
begin
  update public.projects p
     set visibility = 'invited'
   where p.visibility = 'public'
     and (
       lower(coalesce(p.title, ''))   like '%test account%'
       or lower(coalesce(p.summary, '')) like '%test account%'
       or lower(coalesce(p.title, ''))   like '%test work package%'
       or lower(coalesce(p.summary, '')) like '%test work package%'
       or lower(coalesce(p.title, ''))   like '%delete me%'
       or lower(coalesce(p.summary, '')) like '%delete me%'
       or lower(coalesce(p.title, ''))   like '%qa walkthrough%'
       or lower(coalesce(p.summary, '')) like '%qa walkthrough%'
     );
  get diagnostics n = row_count;
  raise notice 'Junk sweep: % public project(s) moved to invited by wording.', n;
end $$;
