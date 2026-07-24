


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE EXTENSION IF NOT EXISTS "pg_net" WITH SCHEMA "extensions";






COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE OR REPLACE FUNCTION "public"."apply_first_guided_action_approved_disposition"("p_operator_action_id" "text", "p_completed_by" "text", "p_completion_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("result_operator_action_id" "text", "result_operator_action_status" "text", "result_review_id" "text", "result_review_status" "text", "result_review_decision" "text", "result_customer_action_id" "text", "result_customer_action_status" "text", "result_enrollment_key" "text", "result_next_step_key" "text", "result_progress_percent" numeric, "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_operator_action public.platform_operator_actions%rowtype;
    v_approval public.platform_approval_requests%rowtype;
    v_review public.review_queue%rowtype;
    v_response public.intake_submissions%rowtype;
    v_customer_action public.action_queue%rowtype;
    v_enrollment public.program_enrollments%rowtype;

    v_now timestamptz := now();
    v_notes text;
begin
    -- --------------------------------------------------------
    -- Required inputs
    -- --------------------------------------------------------

    if p_operator_action_id is null
       or btrim(p_operator_action_id) = ''
    then
        raise exception
            'Operator action ID is required.';
    end if;

    if p_completed_by is null
       or btrim(p_completed_by) = ''
    then
        raise exception
            'Completed-by identity is required.';
    end if;

    v_notes := nullif(btrim(p_completion_notes), '');

    -- --------------------------------------------------------
    -- Resolve and lock operator action
    -- --------------------------------------------------------

    select oa.*
    into v_operator_action
    from public.platform_operator_actions oa
    where oa.operator_action_id =
          upper(btrim(p_operator_action_id))
    for update;

    if not found then
        raise exception
            'Operator action does not exist.';
    end if;

    if v_operator_action.operator_action_type <>
       'approval_followup'
    then
        raise exception
            'Only approval-followup operator actions are supported.';
    end if;

    if v_operator_action.assigned_to <> 'Patrick'
    then
        raise exception
            'The operator action is not assigned to Patrick.';
    end if;

    if v_operator_action.source_table <> 'review_queue'
       or v_operator_action.source_record_id is null
       or v_operator_action.approval_request_id is null
    then
        raise exception
            'Operator action review and approval lineage is incomplete.';
    end if;

    -- --------------------------------------------------------
    -- Resolve approved request and linked review
    -- --------------------------------------------------------

    select ar.*
    into v_approval
    from public.platform_approval_requests ar
    where ar.approval_request_id =
          v_operator_action.approval_request_id;

    if not found then
        raise exception
            'Linked approval request does not exist.';
    end if;

    if v_approval.approval_state_key <> 'approved'
       or v_approval.decision_reason <> 'approve'
       or v_approval.decided_by <> 'Patrick Gridley'
       or v_approval.decided_at is null
    then
        raise exception
            'The linked approval request is not validly approved.';
    end if;

    if v_approval.source_table <> 'review_queue'
       or v_approval.source_record_id <>
          v_operator_action.source_record_id
    then
        raise exception
            'Approval and operator-action review lineage do not match.';
    end if;

    select rq.*
    into v_review
    from public.review_queue rq
    where rq.id::text =
          v_operator_action.source_record_id
    for update;

    if not found then
        raise exception
            'Linked review does not exist.';
    end if;

    if v_review.review_type <>
       '30-Day Guided Action Response Review'
    then
        raise exception
            'Linked review is not a first guided-action response review.';
    end if;

    -- --------------------------------------------------------
    -- Resolve authenticated customer response evidence
    -- --------------------------------------------------------

    select i.*
    into v_response
    from public.intake_submissions i
    where i.submission_id = v_review.submission_id;

    if not found then
        raise exception
            'Linked customer response does not exist.';
    end if;

    if coalesce(v_response.raw_payload ->> 'source', '') <>
       'guided_action_response'
       or coalesce(
              v_response.raw_payload ->> 'launch_gate',
              ''
          ) <> 'GH-IL-LAUNCH-007'
       or coalesce(
              v_response.raw_payload ->> 'provenance',
              ''
          ) <> 'authenticated_customer_submission'
       or coalesce(
              v_response.raw_payload ->> 'response_type',
              ''
          ) <> 'confirm'
    then
        raise exception
            'The linked response is not an authenticated confirmation.';
    end if;

    -- --------------------------------------------------------
    -- Resolve customer action and enrollment
    -- --------------------------------------------------------

    select aq.*
    into v_customer_action
    from public.action_queue aq
    where aq.action_id =
          v_response.raw_payload ->> 'action_id'
    for update;

    if not found then
        raise exception
            'Linked customer guided action does not exist.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
          v_response.raw_payload ->> 'enrollment_key'
    for update;

    if not found then
        raise exception
            'Linked enrollment does not exist.';
    end if;

    -- --------------------------------------------------------
    -- Tenant and environment integrity
    -- --------------------------------------------------------

    if v_response.organization_id is distinct from
       v_enrollment.organization_id
       or v_customer_action.organization_id is distinct from
          v_enrollment.organization_id
       or v_response.environment is distinct from
          v_enrollment.environment
       or v_review.environment is distinct from
          v_enrollment.environment
       or v_approval.environment is distinct from
          v_enrollment.environment
       or v_operator_action.environment is distinct from
          v_enrollment.environment
       or v_customer_action.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'Guided-action disposition tenant or environment mismatch.';
    end if;

    -- --------------------------------------------------------
    -- Idempotent completed replay
    -- --------------------------------------------------------

    if v_operator_action.operator_action_status = 'completed' then
        if v_operator_action.completed_by <>
           btrim(p_completed_by)
           or v_operator_action.action_result <>
              'accepted_no_report_change'
           or v_review.status <> 'completed'
           or v_review.decision <> 'approved'
           or v_customer_action.status <> 'Accepted'
           or v_enrollment.next_step_key <>
              'SELECT-FIRST-TUB'
        then
            raise exception
                'Completed guided-action disposition is inconsistent.';
        end if;

        return query
        select
            v_operator_action.operator_action_id,
            v_operator_action.operator_action_status,
            v_review.review_id,
            v_review.status,
            v_review.decision,
            v_customer_action.action_id,
            v_customer_action.status,
            v_enrollment.enrollment_key,
            v_enrollment.next_step_key,
            v_enrollment.progress_percent,
            'existing_guided_action_disposition_returned'::text,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- New-disposition prerequisites
    -- --------------------------------------------------------

    if v_operator_action.operator_action_status <> 'pending'
       or v_operator_action.completed_by is not null
       or v_operator_action.completed_at is not null
       or v_operator_action.action_result is not null
    then
        raise exception
            'Operator action is not a clean pending action.';
    end if;

    if v_review.status <> 'pending'
       or v_review.decision is not null
       or v_review.decision_date is not null
    then
        raise exception
            'Review is not awaiting operator disposition.';
    end if;

    if v_customer_action.status <> 'Submitted'
    then
        raise exception
            'Customer action is not awaiting review disposition.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.current_step_key <> '30-DAY-PATH'
       or v_enrollment.next_step_key <>
          'GUIDED-ACTION-REVIEW'
       or v_enrollment.progress_percent <> 40.00
    then
        raise exception
            'Enrollment is not at the guided-action review gate.';
    end if;

    if not exists (
        select 1
        from public.customer_artifact_deliveries cad
        where cad.enrollment_id = v_enrollment.id
          and cad.organization_id =
              v_enrollment.organization_id
          and cad.delivery_type =
              'starting_point_report'
          and cad.delivery_status in (
              'available',
              'delivered'
          )
          and cad.customer_visible = true
          and cad.revoked_at is null
          and cad.environment =
              v_enrollment.environment
    ) then
        raise exception
            'The approved Starting Point Report is unavailable.';
    end if;

    -- --------------------------------------------------------
    -- Apply approved no-report-change disposition
    -- --------------------------------------------------------

    update public.review_queue rq
    set
        owner_or_reviewer =
            btrim(p_completed_by),

        status =
            'completed',

        decision =
            'approved',

        decision_date =
            v_now,

        notes =
            concat_ws(
                E'\n',
                nullif(rq.notes, ''),
                'Disposition: accepted with no report change.',
                'Authenticated customer confirmation accepted.',
                'No Starting Point Report revision is required.',
                nullif(v_notes, '')
            ),

        updated_at =
            v_now

    where rq.id = v_review.id
    returning *
    into v_review;

    update public.action_queue aq
    set
        status =
            'Accepted',

        metadata =
            coalesce(aq.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'review_status',
                'completed',
                'review_decision',
                'approved',
                'disposition',
                'accepted_no_report_change',
                'reviewed_by',
                btrim(p_completed_by),
                'reviewed_at',
                v_now,
                'next_step_key',
                'SELECT-FIRST-TUB'
            ),

        updated_at =
            v_now

    where aq.id = v_customer_action.id
    returning *
    into v_customer_action;

    update public.program_enrollments pe
    set
        next_step_key =
            'SELECT-FIRST-TUB',

        progress_percent =
            greatest(pe.progress_percent, 45),

        metadata =
            coalesce(pe.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'first_guided_action_review_status',
                'completed',
                'first_guided_action_review_decision',
                'approved',
                'first_guided_action_disposition',
                'accepted_no_report_change',
                'first_guided_action_reviewed_by',
                btrim(p_completed_by),
                'first_guided_action_reviewed_at',
                v_now,
                'starting_point_report_revision_required',
                false
            ),

        updated_at =
            v_now

    where pe.id = v_enrollment.id
    returning *
    into v_enrollment;

    update public.platform_operator_actions oa
    set
        operator_action_status =
            'completed',

        completed_by =
            btrim(p_completed_by),

        completed_at =
            v_now,

        action_result =
            'accepted_no_report_change',

        action_notes =
            concat_ws(
                E'\n',
                nullif(oa.action_notes, ''),
                nullif(v_notes, '')
            ),

        updated_at =
            v_now

    where oa.id = v_operator_action.id
    returning *
    into v_operator_action;

    -- --------------------------------------------------------
    -- Auditable disposition evidence
    -- --------------------------------------------------------

    insert into public.audit_log (
        actor,
        action,
        entity_type,
        entity_id,
        before_value,
        after_value,
        environment
    )
    values (
        btrim(p_completed_by),
        'first_guided_action_disposition_applied',
        'platform_operator_actions',
        v_operator_action.operator_action_id,

        jsonb_build_object(
            'operator_action_status',
            'pending',
            'review_status',
            'pending',
            'customer_action_status',
            'Submitted',
            'next_step_key',
            'GUIDED-ACTION-REVIEW',
            'progress_percent',
            40
        ),

        jsonb_build_object(
            'operator_action_status',
            v_operator_action.operator_action_status,
            'operator_action_result',
            v_operator_action.action_result,
            'review_id',
            v_review.review_id,
            'review_status',
            v_review.status,
            'review_decision',
            v_review.decision,
            'customer_action_id',
            v_customer_action.action_id,
            'customer_action_status',
            v_customer_action.status,
            'enrollment_key',
            v_enrollment.enrollment_key,
            'next_step_key',
            v_enrollment.next_step_key,
            'progress_percent',
            v_enrollment.progress_percent,
            'starting_point_report_revision_required',
            false
        ),

        v_enrollment.environment
    );

    return query
    select
        v_operator_action.operator_action_id,
        v_operator_action.operator_action_status,
        v_review.review_id,
        v_review.status,
        v_review.decision,
        v_customer_action.action_id,
        v_customer_action.status,
        v_enrollment.enrollment_key,
        v_enrollment.next_step_key,
        v_enrollment.progress_percent,
        'guided_action_disposition_applied'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."apply_first_guided_action_approved_disposition"("p_operator_action_id" "text", "p_completed_by" "text", "p_completion_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."apply_tub_d_approved_disposition"("p_operator_action_id" "text", "p_completed_by" "text", "p_completion_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("result_operator_action_id" "text", "result_operator_action_status" "text", "result_operator_action_result" "text", "result_review_id" "text", "result_review_status" "text", "result_review_decision" "text", "result_customer_action_id" "text", "result_customer_action_status" "text", "result_tub_packet_id" "text", "result_tub_packet_status" "text", "result_enrollment_key" "text", "result_next_step_key" "text", "result_progress_percent" numeric, "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_operator_action
        public.platform_operator_actions%rowtype;

    v_approval
        public.platform_approval_requests%rowtype;

    v_review
        public.review_queue%rowtype;

    v_inventory_submission
        public.intake_submissions%rowtype;

    v_customer_action
        public.action_queue%rowtype;

    v_packet
        public.tub_entry_packets%rowtype;

    v_enrollment
        public.program_enrollments%rowtype;

    v_delivery
        public.customer_artifact_deliveries%rowtype;

    v_artifact
        public.platform_artifacts%rowtype;

    v_version
        public.platform_artifact_versions%rowtype;

    v_now timestamptz := now();
    v_notes text;
    v_source_count integer;
begin
    -- --------------------------------------------------------
    -- Required inputs
    -- --------------------------------------------------------

    if p_operator_action_id is null
       or btrim(p_operator_action_id) = ''
    then
        raise exception
            'Operator action ID is required.';
    end if;

    if p_completed_by is null
       or btrim(p_completed_by) = ''
    then
        raise exception
            'Completed-by identity is required.';
    end if;

    v_notes :=
        nullif(btrim(p_completion_notes), '');

    -- --------------------------------------------------------
    -- Resolve and lock the operator action
    -- --------------------------------------------------------

    select oa.*
    into v_operator_action
    from public.platform_operator_actions oa
    where oa.operator_action_id =
          upper(btrim(p_operator_action_id))
    for update;

    if not found then
        raise exception
            'Operator action does not exist.';
    end if;

    if v_operator_action.operator_action_type <>
       'approval_followup'
       or v_operator_action.assigned_to <> 'Patrick'
       or v_operator_action.source_table <> 'review_queue'
       or v_operator_action.source_record_id is null
       or v_operator_action.approval_request_id is null
    then
        raise exception
            'Operator action does not satisfy the TUB-D approval-followup contract.';
    end if;

    -- --------------------------------------------------------
    -- Resolve the approved request
    -- --------------------------------------------------------

    select ar.*
    into v_approval
    from public.platform_approval_requests ar
    where ar.approval_request_id =
          v_operator_action.approval_request_id;

    if not found then
        raise exception
            'Linked approval request does not exist.';
    end if;

    if v_approval.approval_state_key <> 'approved'
       or v_approval.decision_reason <> 'approve'
       or v_approval.decided_by <> 'Patrick Gridley'
       or v_approval.decided_at is null
       or v_approval.source_table <> 'review_queue'
       or v_approval.source_record_id <>
          v_operator_action.source_record_id
    then
        raise exception
            'Linked approval request is not validly approved for this operator action.';
    end if;

    -- --------------------------------------------------------
    -- Resolve and lock the packet-linked TUB-D review
    -- --------------------------------------------------------

    select rq.*
    into v_review
    from public.review_queue rq
    where rq.id::text =
          v_operator_action.source_record_id
    for update;

    if not found then
        raise exception
            'Linked review does not exist.';
    end if;

    if v_review.review_type <>
       'TUB-D Source and Evidence Inventory Review'
       or v_review.packet_id is null
       or v_review.submission_id is null
    then
        raise exception
            'Linked review is not an authorized TUB-D inventory review.';
    end if;

    -- --------------------------------------------------------
    -- Resolve authenticated inventory submission
    -- --------------------------------------------------------

    select i.*
    into v_inventory_submission
    from public.intake_submissions i
    where i.submission_id =
          v_review.submission_id;

    if not found then
        raise exception
            'Linked TUB-D inventory submission does not exist.';
    end if;

    if coalesce(
           v_inventory_submission.raw_payload
               ->> 'source',
           ''
       ) <> 'tub_d_source_inventory'

       or coalesce(
              v_inventory_submission.raw_payload
                  ->> 'launch_gate',
              ''
          ) <> 'GH-IL-LAUNCH-008'

       or coalesce(
              v_inventory_submission.raw_payload
                  ->> 'provenance',
              ''
          ) <> 'authenticated_customer_submission'

       or coalesce(
              v_inventory_submission.raw_payload
                  ->> 'guided_action_key',
              ''
          ) <> 'COLLECT-TUB-D-SOURCES'

       or coalesce(
              v_inventory_submission.raw_payload
                  ->> 'expected_evidence_type',
              ''
          ) <> 'source_and_evidence_inventory'

       or jsonb_typeof(
              v_inventory_submission.raw_payload
                  -> 'source_inventory'
          ) <> 'array'
    then
        raise exception
            'Linked submission is not an authenticated TUB-D source inventory.';
    end if;

    v_source_count :=
        jsonb_array_length(
            v_inventory_submission.raw_payload
                -> 'source_inventory'
        );

    if v_source_count < 1
       or coalesce(
              (
                  v_inventory_submission.raw_payload
                      ->> 'source_count'
              )::integer,
              0
          ) <> v_source_count
    then
        raise exception
            'TUB-D inventory source count is invalid.';
    end if;

    -- --------------------------------------------------------
    -- Resolve customer action, packet, and enrollment
    -- --------------------------------------------------------

    select aq.*
    into v_customer_action
    from public.action_queue aq
    where aq.action_id =
          v_inventory_submission.raw_payload
              ->> 'action_id'
    for update;

    if not found then
        raise exception
            'Linked TUB-D customer action does not exist.';
    end if;

    select tep.*
    into v_packet
    from public.tub_entry_packets tep
    where tep.packet_id =
          v_review.packet_id
      and tep.packet_id =
          v_inventory_submission.raw_payload
              ->> 'tub_packet_id'
    for update;

    if not found then
        raise exception
            'Linked TUB-D packet does not exist.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
          v_inventory_submission.raw_payload
              ->> 'enrollment_key'
    for update;

    if not found then
        raise exception
            'Linked enrollment does not exist.';
    end if;

    -- --------------------------------------------------------
    -- Tenant, environment, and authority integrity
    -- --------------------------------------------------------

    if v_inventory_submission.organization_id is distinct from
       v_enrollment.organization_id

       or v_customer_action.organization_id is distinct from
          v_enrollment.organization_id

       or v_inventory_submission.environment is distinct from
          v_enrollment.environment

       or v_customer_action.environment is distinct from
          v_enrollment.environment

       or v_packet.environment is distinct from
          v_enrollment.environment

       or v_review.environment is distinct from
          v_enrollment.environment

       or v_approval.environment is distinct from
          v_enrollment.environment

       or v_operator_action.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'TUB-D disposition tenant or environment mismatch.';
    end if;

    if v_customer_action.action_id <>
       coalesce(
           v_enrollment.metadata
               ->> 'current_guided_action_id',
           ''
       )

       or v_customer_action.action_id <>
          coalesce(
              v_enrollment.metadata
                  ->> 'selected_tub_action_id',
              ''
          )

       or v_packet.packet_id <>
          coalesce(
              v_enrollment.metadata
                  ->> 'selected_tub_packet_id',
              ''
          )

       or v_review.review_id <>
          coalesce(
              v_enrollment.metadata
                  ->> 'tub_d_inventory_review_id',
              ''
          )

       or v_inventory_submission.submission_id <>
          coalesce(
              v_enrollment.metadata
                  ->> 'tub_d_inventory_submission_id',
              ''
          )
    then
        raise exception
            'TUB-D disposition does not match enrollment authority.';
    end if;

    -- --------------------------------------------------------
    -- Require unchanged current Starting Point Report lineage
    -- --------------------------------------------------------

    select cad.*
    into v_delivery
    from public.customer_artifact_deliveries cad
    where cad.enrollment_id =
          v_enrollment.id
      and cad.organization_id =
          v_enrollment.organization_id
      and cad.delivery_type =
          'starting_point_report'
      and cad.delivery_status in (
          'available',
          'delivered'
      )
      and cad.customer_visible = true
      and cad.made_available_at is not null
      and cad.revoked_at is null
      and cad.environment =
          v_enrollment.environment
    order by cad.made_available_at desc
    limit 1
    for update;

    if not found then
        raise exception
            'A current customer-visible Starting Point Report is required.';
    end if;

    select pa.*
    into v_artifact
    from public.platform_artifacts pa
    where pa.id =
          v_delivery.artifact_id
    for update;

    if not found
       or v_artifact.artifact_type <>
          'starting_point_report'
       or v_artifact.artifact_status <> 'active'
       or v_artifact.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'Current Starting Point Report artifact contract is invalid.';
    end if;

    select pav.*
    into v_version
    from public.platform_artifact_versions pav
    where pav.id =
          v_delivery.artifact_version_id
      and pav.artifact_id =
          v_artifact.id
    for update;

    if not found
       or v_version.version_status <> 'current'
       or v_version.is_current is not true
       or v_version.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'Current Starting Point Report version contract is invalid.';
    end if;

    -- --------------------------------------------------------
    -- Idempotent completed replay
    -- --------------------------------------------------------

    if v_operator_action.operator_action_status = 'completed' then
        if v_operator_action.completed_by <>
           btrim(p_completed_by)

           or v_operator_action.action_result <>
              'tub_d_inventory_approved_for_artifact_revision'

           or v_review.status <> 'completed'

           or v_review.decision <> 'approved'

           or v_customer_action.status <> 'Accepted'

           or v_packet.packet_status <>
              'reviewed_complete'

           or v_enrollment.next_step_key <>
              'REVISE-STARTING-POINT-REPORT'

           or v_enrollment.progress_percent < 65
        then
            raise exception
                'Completed TUB-D disposition state is inconsistent.';
        end if;

        return query
        select
            v_operator_action.operator_action_id,
            v_operator_action.operator_action_status,
            v_operator_action.action_result,
            v_review.review_id,
            v_review.status,
            v_review.decision,
            v_customer_action.action_id,
            v_customer_action.status,
            v_packet.packet_id,
            v_packet.packet_status,
            v_enrollment.enrollment_key,
            v_enrollment.next_step_key,
            v_enrollment.progress_percent,
            'existing_tub_d_disposition_returned'::text,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- New-disposition prerequisites
    -- --------------------------------------------------------

    if v_operator_action.operator_action_status <> 'pending'
       or v_operator_action.completed_by is not null
       or v_operator_action.completed_at is not null
       or v_operator_action.action_result is not null
    then
        raise exception
            'Operator action is not a clean pending action.';
    end if;

    if v_review.status <> 'pending'
       or v_review.decision is not null
       or v_review.decision_date is not null
    then
        raise exception
            'TUB-D review is not awaiting operator disposition.';
    end if;

    if v_customer_action.status <> 'Submitted'
       or v_customer_action.source <> 'GH-IL-LAUNCH-008'
       or v_customer_action.action_type <>
          'customer_guided_action'
       or v_customer_action.metadata
              ->> 'guided_action_key' <>
          'COLLECT-TUB-D-SOURCES'
    then
        raise exception
            'Customer TUB-D action is not awaiting disposition.';
    end if;

    if v_packet.packet_status <>
       'draft_pending_review'
       or v_packet.primary_collection_path <>
          'TUB-D / Source and Evidence Organization'
    then
        raise exception
            'TUB-D packet is not awaiting review completion.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.current_step_key <> '30-DAY-PATH'
       or v_enrollment.next_step_key <>
          'GUIDED-ACTION-REVIEW'
       or v_enrollment.progress_percent <> 55.00
    then
        raise exception
            'Enrollment is not at the TUB-D review gate.';
    end if;

    -- --------------------------------------------------------
    -- Apply approved TUB-D disposition
    -- --------------------------------------------------------

    update public.review_queue rq
    set
        owner_or_reviewer =
            btrim(p_completed_by),

        status =
            'completed',

        decision =
            'approved',

        decision_date =
            v_now,

        notes =
            concat_ws(
                E'\n',
                nullif(rq.notes, ''),
                'Disposition: TUB-D source inventory approved.',
                format(
                    'Validated source inventory contains %s traceable source item(s).',
                    v_source_count
                ),
                'Listed sources remain governed by their individual approval and access states.',
                'No listed source is promoted to governed knowledge solely by this disposition.',
                'Starting Point Report revision is authorized as a separate controlled artifact-version step.',
                nullif(v_notes, '')
            ),

        updated_at =
            v_now

    where rq.id =
          v_review.id
    returning *
    into v_review;

    update public.action_queue aq
    set
        status =
            'Accepted',

        metadata =
            coalesce(aq.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'review_status',
                'completed',

                'review_decision',
                'approved',

                'disposition',
                'tub_d_inventory_approved_for_artifact_revision',

                'reviewed_by',
                btrim(p_completed_by),

                'reviewed_at',
                v_now,

                'approved_source_count',
                v_source_count,

                'next_step_key',
                'REVISE-STARTING-POINT-REPORT'
            ),

        updated_at =
            v_now

    where aq.id =
          v_customer_action.id
    returning *
    into v_customer_action;

    update public.tub_entry_packets tep
    set
        packet_status =
            'reviewed_complete',

        reviewer_notes =
            concat_ws(
                E'\n',
                nullif(tep.reviewer_notes, ''),
                format(
                    'Reviewed and approved by %s on %s.',
                    btrim(p_completed_by),
                    v_now
                ),
                format(
                    'Approved inventory source count: %s.',
                    v_source_count
                ),
                'Packet completion authorizes controlled Starting Point Report revision.',
                'No source was promoted to governed knowledge solely by being listed.',
                nullif(v_notes, '')
            ),

        missing_context_log =
            concat_ws(
                E'\n',
                nullif(tep.missing_context_log, ''),
                coalesce(
                    nullif(
                        v_inventory_submission.raw_payload
                            ->> 'missing_sources',
                        ''
                    ),
                    'No additional missing-source statement was provided.'
                )
            ),

        carry_forward_summary =
            concat_ws(
                E'\n',
                nullif(tep.carry_forward_summary, ''),
                format(
                    'TUB-D customer inventory reviewed and approved with %s traceable source item(s).',
                    v_source_count
                ),
                'Next controlled activity: revise and publish Starting Point Report version 2.',
                'Current version 1 remains authoritative until the revised version is separately registered and published.'
            ),

        governance_notes =
            concat_ws(
                E'\n',
                nullif(tep.governance_notes, ''),
                'TUB-D disposition: reviewed_complete.',
                'Approved downstream use: controlled Starting Point Report revision.',
                'Knowledge promotion remains separately governed.'
            ),

        updated_at =
            v_now

    where tep.id =
          v_packet.id
    returning *
    into v_packet;

    update public.program_enrollments pe
    set
        next_step_key =
            'REVISE-STARTING-POINT-REPORT',

        progress_percent =
            greatest(pe.progress_percent, 65),

        metadata =
            coalesce(pe.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'tub_d_inventory_review_status',
                'completed',

                'tub_d_inventory_review_decision',
                'approved',

                'tub_d_inventory_disposition',
                'tub_d_inventory_approved_for_artifact_revision',

                'tub_d_inventory_reviewed_by',
                btrim(p_completed_by),

                'tub_d_inventory_reviewed_at',
                v_now,

                'tub_d_inventory_approved_source_count',
                v_source_count,

                'tub_d_packet_status',
                'reviewed_complete',

                'starting_point_report_revision_required',
                true,

                'starting_point_report_revision_source_packet_id',
                v_packet.packet_id,

                'starting_point_report_revision_source_submission_id',
                v_inventory_submission.submission_id,

                'starting_point_report_current_artifact_id',
                v_artifact.id,

                'starting_point_report_current_version_id',
                v_version.id,

                'starting_point_report_current_version_label',
                v_version.version_label,

                'starting_point_report_revision_authorized_at',
                v_now
            ),

        updated_at =
            v_now

    where pe.id =
          v_enrollment.id
    returning *
    into v_enrollment;

    update public.platform_operator_actions oa
    set
        operator_action_status =
            'completed',

        completed_by =
            btrim(p_completed_by),

        completed_at =
            v_now,

        action_result =
            'tub_d_inventory_approved_for_artifact_revision',

        action_notes =
            concat_ws(
                E'\n',
                nullif(oa.action_notes, ''),
                nullif(v_notes, ''),
                format(
                    'TUB-D source inventory approved with %s traceable source item(s).',
                    v_source_count
                ),
                'Starting Point Report version 2 revision is authorized.',
                'Current published version remains unchanged until separate artifact-version publication.'
            ),

        updated_at =
            v_now

    where oa.id =
          v_operator_action.id
    returning *
    into v_operator_action;

    -- --------------------------------------------------------
    -- Auditable disposition evidence
    -- --------------------------------------------------------

    insert into public.audit_log (
        actor,
        action,
        entity_type,
        entity_id,
        before_value,
        after_value,
        environment
    )
    values (
        btrim(p_completed_by),

        'tub_d_approved_disposition_applied',

        'platform_operator_actions',

        v_operator_action.operator_action_id,

        jsonb_build_object(
            'operator_action_status',
            'pending',

            'review_status',
            'pending',

            'customer_action_status',
            'Submitted',

            'packet_status',
            'draft_pending_review',

            'next_step_key',
            'GUIDED-ACTION-REVIEW',

            'progress_percent',
            55
        ),

        jsonb_build_object(
            'operator_action_status',
            v_operator_action.operator_action_status,

            'operator_action_result',
            v_operator_action.action_result,

            'review_id',
            v_review.review_id,

            'review_status',
            v_review.status,

            'review_decision',
            v_review.decision,

            'customer_action_id',
            v_customer_action.action_id,

            'customer_action_status',
            v_customer_action.status,

            'tub_packet_id',
            v_packet.packet_id,

            'tub_packet_status',
            v_packet.packet_status,

            'approved_source_count',
            v_source_count,

            'enrollment_key',
            v_enrollment.enrollment_key,

            'next_step_key',
            v_enrollment.next_step_key,

            'progress_percent',
            v_enrollment.progress_percent,

            'starting_point_report_revision_required',
            true,

            'starting_point_report_current_version_id',
            v_version.id
        ),

        v_enrollment.environment
    );

    return query
    select
        v_operator_action.operator_action_id,
        v_operator_action.operator_action_status,
        v_operator_action.action_result,
        v_review.review_id,
        v_review.status,
        v_review.decision,
        v_customer_action.action_id,
        v_customer_action.status,
        v_packet.packet_id,
        v_packet.packet_status,
        v_enrollment.enrollment_key,
        v_enrollment.next_step_key,
        v_enrollment.progress_percent,
        'tub_d_approved_disposition_applied'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."apply_tub_d_approved_disposition"("p_operator_action_id" "text", "p_completed_by" "text", "p_completion_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."approve_and_publish_starting_point_report"("p_delivery_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_approved_by" "text", "p_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("result_delivery_id" "uuid", "result_delivery_key" "text", "result_delivery_status" "text", "result_customer_visible" boolean, "result_artifact_id" "uuid", "result_artifact_version_id" "uuid", "result_artifact_uri" "text", "result_enrollment_key" "text", "result_deliverable_status" "text", "result_current_step_key" "text", "result_next_step_key" "text", "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_delivery public.customer_artifact_deliveries%rowtype;
    v_artifact public.platform_artifacts%rowtype;
    v_version public.platform_artifact_versions%rowtype;
    v_enrollment public.program_enrollments%rowtype;

    v_artifact_uri text;
    v_checksum text;
    v_now timestamptz := now();
begin
    if p_delivery_key is null
       or btrim(p_delivery_key) = ''
    then
        raise exception
            'Delivery key is required.';
    end if;

    if p_artifact_uri is null
       or btrim(p_artifact_uri) = ''
    then
        raise exception
            'A non-empty artifact URI is required before publication.';
    end if;

    if p_approved_by is null
       or btrim(p_approved_by) = ''
    then
        raise exception
            'Approved-by identity is required.';
    end if;

    v_artifact_uri := btrim(p_artifact_uri);
    v_checksum := nullif(btrim(p_checksum), '');

    select cad.*
    into v_delivery
    from public.customer_artifact_deliveries cad
    where cad.delivery_key = upper(btrim(p_delivery_key))
    for update;

    if not found then
        raise exception
            'Customer artifact delivery does not exist.';
    end if;

    if v_delivery.delivery_type <> 'starting_point_report' then
        raise exception
            'Delivery is not a Starting Point Report.';
    end if;

    select a.*
    into v_artifact
    from public.platform_artifacts a
    where a.id = v_delivery.artifact_id
    for update;

    if not found then
        raise exception
            'Linked artifact does not exist.';
    end if;

    select av.*
    into v_version
    from public.platform_artifact_versions av
    where av.id = v_delivery.artifact_version_id
    for update;

    if not found then
        raise exception
            'Linked artifact version does not exist.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.id = v_delivery.enrollment_id
    for update;

    if not found then
        raise exception
            'Linked enrollment does not exist.';
    end if;

    if v_delivery.organization_id <> v_enrollment.organization_id then
        raise exception
            'Delivery organization does not match the enrollment organization.';
    end if;

    if v_delivery.environment <> v_enrollment.environment
       or v_artifact.environment <> v_enrollment.environment
       or v_version.environment <> v_enrollment.environment
    then
        raise exception
            'Delivery, artifact, version, and enrollment environments must match.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
    then
        raise exception
            'Publication requires an active, payment-verified enrollment.';
    end if;

    if v_artifact.artifact_type <> 'starting_point_report'
       or v_artifact.artifact_status <> 'active'
    then
        raise exception
            'Linked artifact is not an active Starting Point Report.';
    end if;

    if v_version.artifact_id <> v_artifact.id then
        raise exception
            'Linked artifact version does not belong to the artifact.';
    end if;

    if not v_version.is_current
       or v_version.version_status <> 'current'
    then
        raise exception
            'Publication requires the current artifact version.';
    end if;

    if v_delivery.delivery_status in ('available', 'delivered')
       and v_delivery.customer_visible = true
    then
        if coalesce(v_version.artifact_uri, '') <>
           v_artifact_uri
           or coalesce(v_version.checksum, '') <>
              coalesce(v_checksum, '')
        then
            raise exception
                'Published report replay conflicts with the existing artifact content.';
        end if;

        return query
        select
            v_delivery.id,
            v_delivery.delivery_key,
            v_delivery.delivery_status,
            v_delivery.customer_visible,
            v_artifact.id,
            v_version.id,
            v_version.artifact_uri,
            v_enrollment.enrollment_key,
            v_enrollment.deliverable_status,
            v_enrollment.current_step_key,
            v_enrollment.next_step_key,
            'existing_published_report_returned'::text,
            true;

        return;
    end if;

    if v_delivery.delivery_status <> 'pending_review' then
        raise exception
            'Only a pending-review delivery may be approved and published.';
    end if;

    if v_delivery.customer_visible then
        raise exception
            'Pending-review delivery must not already be customer-visible.';
    end if;

    update public.platform_artifact_versions av
    set
        artifact_uri = v_artifact_uri,
        checksum = v_checksum,
        updated_at = v_now
    where av.id = v_version.id
    returning *
    into v_version;

    update public.platform_artifacts a
    set
        artifact_uri = v_artifact_uri,
        storage_provider = 'external_uri',
        checksum = v_checksum,
        version_label = v_version.version_label,
        updated_at = v_now
    where a.id = v_artifact.id
    returning *
    into v_artifact;

    update public.customer_artifact_deliveries cad
    set
        delivery_status = 'available',
        customer_visible = true,
        approved_by = btrim(p_approved_by),
        approved_at = v_now,
        made_available_at = v_now,
        notes = concat_ws(
            E'\n',
            nullif(cad.notes, ''),
            nullif(btrim(p_notes), '')
        ),
        metadata =
            coalesce(cad.metadata, '{}'::jsonb) ||
            jsonb_build_object(
                'published_artifact_uri',
                v_artifact_uri,
                'published_checksum',
                v_checksum,
                'published_by',
                btrim(p_approved_by),
                'published_at',
                v_now
            ),
        updated_at = v_now
    where cad.id = v_delivery.id
    returning *
    into v_delivery;

    update public.program_enrollments pe
    set
        intake_status = 'approved',
        deliverable_status = 'ready',
        current_step_key = 'STARTING-POINT-REPORT',
        next_step_key = '30-DAY-PATH',
        progress_percent = greatest(pe.progress_percent, 30),
        metadata =
            coalesce(pe.metadata, '{}'::jsonb) ||
            jsonb_build_object(
                'starting_point_report_published_at',
                v_now,
                'starting_point_report_artifact_uri',
                v_artifact_uri,
                'starting_point_report_delivery_status',
                'available'
            ),
        updated_at = v_now
    where pe.id = v_enrollment.id
    returning *
    into v_enrollment;

    return query
    select
        v_delivery.id,
        v_delivery.delivery_key,
        v_delivery.delivery_status,
        v_delivery.customer_visible,
        v_artifact.id,
        v_version.id,
        v_version.artifact_uri,
        v_enrollment.enrollment_key,
        v_enrollment.deliverable_status,
        v_enrollment.current_step_key,
        v_enrollment.next_step_key,
        'starting_point_report_published'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."approve_and_publish_starting_point_report"("p_delivery_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_approved_by" "text", "p_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."approve_approval_request_and_enqueue"("p_approval_request_id" "text", "p_decided_by" "text", "p_decision_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("result_approval_request_id" "text", "result_approval_state_key" "text", "result_execution_key" "text", "result_work_queue_id" "text", "processing_result" "text", "result_execution_status" "text", "result_queue_status" "text", "result_decided_at" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_request public.platform_approval_requests%rowtype;
    v_decision public.platform_approval_decisions%rowtype;
    v_rule public.platform_automation_rules%rowtype;
    v_action public.platform_automation_actions%rowtype;
    v_event public.platform_automation_events%rowtype;

    v_existing_execution
        public.platform_automation_executions%rowtype;
    v_existing_queue
        public.platform_automation_work_queue%rowtype;

    v_execution_key text;
    v_work_queue_id text;
    v_idempotency_key text;
    v_source_label text;
    v_scheduled_for timestamptz;
    v_decided_at timestamptz;
    v_notes text;
begin
    -- --------------------------------------------------------
    -- Input validation
    -- --------------------------------------------------------

    if p_approval_request_id is null
       or btrim(p_approval_request_id) = ''
    then
        raise exception
            'Approval request ID is required.';
    end if;

    if p_decided_by is null
       or btrim(p_decided_by) = ''
    then
        raise exception
            'Decided-by identity is required.';
    end if;

    v_notes := nullif(btrim(p_decision_notes), '');

    -- --------------------------------------------------------
    -- Resolve approval request
    -- --------------------------------------------------------

    select ar.*
    into v_request
    from public.platform_approval_requests ar
    where ar.approval_request_id =
        btrim(p_approval_request_id);

    if not found then
        raise exception
            'Approval request does not exist.';
    end if;

    -- --------------------------------------------------------
    -- Serialize approval attempts for this request
    -- --------------------------------------------------------

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'approval_decision:' ||
            v_request.approval_request_id,
            0
        )
    );

    -- Refresh after acquiring the lock.

    select ar.*
    into v_request
    from public.platform_approval_requests ar
    where ar.approval_request_id =
        btrim(p_approval_request_id)
    for update;

    -- --------------------------------------------------------
    -- Resolve approved decision contract
    -- --------------------------------------------------------

    select d.*
    into v_decision
    from public.platform_approval_decisions d
    where d.decision_key = 'approve'
      and d.target_approval_state_key = 'approved'
      and d.is_positive_decision = true
      and d.is_negative_decision = false
      and d.is_active = true;

    if not found then
        raise exception
            'Active approve decision contract does not exist.';
    end if;

    -- --------------------------------------------------------
    -- Resolve registered automation route
    -- --------------------------------------------------------

    select e.*
    into v_event
    from public.platform_automation_events e
    where e.event_key = 'approval_approved';

    if not found
       or v_event.is_active is distinct from true
    then
        raise exception
            'Approval-approved event is missing or inactive.';
    end if;

    select r.*
    into v_rule
    from public.platform_automation_rules r
    where r.rule_key =
        'rule_approval_approved_create_operator_action';

    if not found then
        raise exception
            'Approval-approved automation rule does not exist.';
    end if;

    select a.*
    into v_action
    from public.platform_automation_actions a
    where a.action_key = 'create_operator_action';

    if not found then
        raise exception
            'Create-operator-action automation action does not exist.';
    end if;

    if v_rule.event_key <> 'approval_approved'
       or v_rule.action_key <> 'create_operator_action'
       or v_rule.is_active is distinct from true
    then
        raise exception
            'Approval-approved automation rule contract is invalid.';
    end if;

    if v_action.is_active is distinct from true
       or v_action.handler_type <> 'application_route'
       or v_action.handler_name <> 'create_operator_action'
    then
        raise exception
            'Create-operator-action handler contract is invalid.';
    end if;

    if coalesce(
        v_action.handler_configuration
            ->> 'requires_source_layer',
        ''
    ) <> 'approval_request'
    then
        raise exception
            'Create-operator-action source-layer contract is invalid.';
    end if;

    if coalesce(
        v_action.handler_configuration
            ->> 'requires_approval_state',
        ''
    ) <> 'approved'
    then
        raise exception
            'Create-operator-action approval-state contract is invalid.';
    end if;

    if v_rule.environment not in (
        'all',
        v_request.environment
    )
    then
        raise exception
            'Automation rule environment does not match approval request.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic execution and queue identities
    -- --------------------------------------------------------

    v_execution_key :=
        'EXEC-IL-' ||
        upper(
            trim(
                both '-'
                from regexp_replace(
                    v_request.approval_request_id,
                    '[^A-Za-z0-9]+',
                    '-',
                    'g'
                )
            )
        ) ||
        '-CREATE-OPERATOR-ACTION';

    v_work_queue_id :=
        'WQ-IL-' ||
        upper(
            trim(
                both '-'
                from regexp_replace(
                    v_request.approval_request_id,
                    '[^A-Za-z0-9]+',
                    '-',
                    'g'
                )
            )
        ) ||
        '-CREATE-OPERATOR-ACTION';

    v_idempotency_key :=
        'IDEMP-IL-' ||
        upper(
            trim(
                both '-'
                from regexp_replace(
                    v_request.approval_request_id,
                    '[^A-Za-z0-9]+',
                    '-',
                    'g'
                )
            )
        ) ||
        '-CREATE-OPERATOR-ACTION';

    -- --------------------------------------------------------
    -- Existing approved replay
    -- --------------------------------------------------------

    if v_request.approval_state_key = 'approved' then
        if v_request.decision_reason <> 'approve'
           or v_request.decided_at is null
           or v_request.decided_by is null
        then
            raise exception
                'Approval request has an inconsistent approved state.';
        end if;

        select e.*
        into v_existing_execution
        from public.platform_automation_executions e
        where e.execution_key = v_execution_key
          and e.event_key = 'approval_approved'
          and e.rule_key = v_rule.rule_key
          and e.action_key = v_action.action_key
          and e.source_table =
              'platform_approval_requests'
          and e.source_record_id =
              v_request.approval_request_id;

        if not found then
            raise exception
                'Approved request has no matching automation execution.';
        end if;

        select q.*
        into v_existing_queue
        from public.platform_automation_work_queue q
        where q.work_queue_id = v_work_queue_id
          and q.execution_key =
              v_existing_execution.execution_key;

        if not found then
            raise exception
                'Approved request execution has no work queue item.';
        end if;

        return query
        select
            v_request.approval_request_id,
            v_request.approval_state_key,
            v_existing_execution.execution_key,
            v_existing_queue.work_queue_id,
            'existing_approval_and_enqueue_returned'::text,
            v_existing_execution.execution_status,
            v_existing_queue.queue_status,
            v_request.decided_at;

        return;
    end if;

    -- --------------------------------------------------------
    -- Reject conflicting terminal or non-pending states
    -- --------------------------------------------------------

    if v_request.approval_state_key <> 'pending_approval'
       or v_request.decided_at is not null
       or v_request.decided_by is not null
    then
        raise exception
            'Approval request is not eligible for approval.';
    end if;

    if exists (
        select 1
        from public.platform_operator_actions oa
        where oa.approval_request_id =
            v_request.approval_request_id
    )
    then
        raise exception
            'An operator action already exists for this approval request.';
    end if;

    if exists (
        select 1
        from public.platform_automation_executions e
        where e.execution_key = v_execution_key
           or e.idempotency_key = v_idempotency_key
           or (
                e.event_key = 'approval_approved'
                and e.source_table =
                    'platform_approval_requests'
                and e.source_record_id =
                    v_request.approval_request_id
           )
    )
    then
        raise exception
            'A conflicting approval-approved execution already exists.';
    end if;

    -- --------------------------------------------------------
    -- Record human approval
    -- --------------------------------------------------------

    v_decided_at := now();

    update public.platform_approval_requests ar
    set
        approval_state_key =
            v_decision.target_approval_state_key,
        decided_by = btrim(p_decided_by),
        decided_at = v_decided_at,
        decision_reason = v_decision.decision_key,
        decision_notes = v_notes,
        updated_at = v_decided_at
    where ar.id = v_request.id;

    -- --------------------------------------------------------
    -- Create pending automation execution
    -- --------------------------------------------------------

    v_source_label :=
        v_request.approval_request_id ||
        ' - approved ' ||
        coalesce(
            nullif(btrim(v_request.approval_type), ''),
            'approval request'
        );

    v_scheduled_for := v_decided_at;

    insert into public.platform_automation_executions (
        execution_key,
        event_key,
        rule_key,
        action_key,
        source_table,
        source_record_id,
        source_record_label,
        execution_status,
        idempotency_key,
        execution_attempt,
        execution_notes,
        environment,
        retry_policy_key,
        parent_execution_key
    )
    values (
        v_execution_key,
        'approval_approved',
        v_rule.rule_key,
        v_action.action_key,
        'platform_approval_requests',
        v_request.approval_request_id,
        v_source_label,
        'pending',
        v_idempotency_key,
        1,
        format(
            'Approval request %s approved by %s and queued for create_operator_action.',
            v_request.approval_request_id,
            btrim(p_decided_by)
        ),
        v_request.environment,
        v_rule.retry_policy_key,
        null
    );

    -- --------------------------------------------------------
    -- Create queued work item
    -- --------------------------------------------------------

    insert into public.platform_automation_work_queue (
        work_queue_id,
        execution_key,
        queue_status,
        scheduled_for,
        claimed_at,
        claimed_by,
        completed_at,
        failed_at,
        worker_name,
        execution_result,
        execution_notes,
        environment
    )
    values (
        v_work_queue_id,
        v_execution_key,
        'queued',
        v_scheduled_for,
        null,
        null,
        null,
        null,
        null,
        null,
        format(
            'Queued create_operator_action for approved request %s.',
            v_request.approval_request_id
        ),
        v_request.environment
    );

    return query
    select
        v_request.approval_request_id,
        'approved'::text,
        v_execution_key,
        v_work_queue_id,
        'approval_recorded_and_queue_created'::text,
        'pending'::text,
        'queued'::text,
        v_decided_at;
end;
$$;


ALTER FUNCTION "public"."approve_approval_request_and_enqueue"("p_approval_request_id" "text", "p_decided_by" "text", "p_decision_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."claim_next_automation_work_item"("p_environment" "text", "p_claimed_by" "text", "p_worker_name" "text") RETURNS TABLE("id" "uuid", "work_queue_id" "text", "execution_key" "text", "queue_status" "text", "scheduled_for" timestamp with time zone, "claimed_at" timestamp with time zone, "claimed_by" "text", "worker_name" "text", "environment" "text")
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
BEGIN
    RETURN QUERY
    WITH next_item AS (
        SELECT q.id
        FROM public.platform_automation_work_queue q
        JOIN public.platform_automation_executions e
            ON e.execution_key = q.execution_key
        WHERE q.queue_status = 'queued'
          AND q.environment = p_environment
          AND q.scheduled_for <= now()
          AND e.execution_status = 'pending'
          AND e.environment = p_environment
        ORDER BY
            q.scheduled_for,
            q.created_at,
            q.id
        FOR UPDATE OF q SKIP LOCKED
        LIMIT 1
    ),
    claimed_item AS (
        UPDATE public.platform_automation_work_queue q
        SET
            queue_status = 'claimed',
            claimed_at = now(),
            claimed_by = p_claimed_by,
            worker_name = p_worker_name,
            updated_at = now()
        FROM next_item
        WHERE q.id = next_item.id
        RETURNING
            q.id,
            q.work_queue_id,
            q.execution_key,
            q.queue_status,
            q.scheduled_for,
            q.claimed_at,
            q.claimed_by,
            q.worker_name,
            q.environment
    ),
    execution_update AS (
        UPDATE public.platform_automation_executions e
        SET
            execution_status = 'running',
            started_at = COALESCE(e.started_at, now()),
            updated_at = now()
        FROM claimed_item c
        WHERE e.execution_key = c.execution_key
          AND e.execution_status = 'pending'
        RETURNING e.execution_key
    )
    SELECT
        c.id,
        c.work_queue_id,
        c.execution_key,
        c.queue_status,
        c.scheduled_for,
        c.claimed_at,
        c.claimed_by,
        c.worker_name,
        c.environment
    FROM claimed_item c
    JOIN execution_update eu
        ON eu.execution_key = c.execution_key;
END;
$$;


ALTER FUNCTION "public"."claim_next_automation_work_item"("p_environment" "text", "p_claimed_by" "text", "p_worker_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."complete_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text", "p_invocation_result" "text", "p_response_payload" "jsonb") RETURNS TABLE("invocation_key" "text", "execution_key" "text", "work_queue_id" "text", "invocation_status" "text", "completed_at" timestamp with time zone, "invocation_result" "text", "response_payload" "jsonb")
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
BEGIN
    RETURN QUERY
    WITH eligible_invocation AS (
        SELECT
            i.invocation_key
        FROM public.platform_automation_invocations i
        JOIN public.platform_automation_executions e
            ON e.execution_key = i.execution_key
        JOIN public.platform_automation_work_queue q
            ON q.work_queue_id = i.work_queue_id
           AND q.execution_key = i.execution_key
        WHERE i.invocation_key = p_invocation_key
          AND i.worker_name = p_worker_name
          AND i.invocation_status = 'running'
          AND i.started_at IS NOT NULL
          AND i.completed_at IS NULL
          AND i.failed_at IS NULL
          AND e.execution_status = 'running'
          AND q.queue_status = 'claimed'
          AND q.worker_name = p_worker_name
          AND q.environment = i.environment
          AND e.environment = i.environment
        FOR UPDATE OF i
    ),
    completed_invocation AS (
        UPDATE public.platform_automation_invocations i
        SET
            invocation_status = 'completed',
            invocation_result = p_invocation_result,
            response_payload = p_response_payload,
            error_message = NULL,
            completed_at = now(),
            updated_at = now()
        FROM eligible_invocation eligible
        WHERE i.invocation_key = eligible.invocation_key
        RETURNING
            i.invocation_key,
            i.execution_key,
            i.work_queue_id,
            i.invocation_status,
            i.completed_at,
            i.invocation_result,
            i.response_payload
    )
    SELECT
        c.invocation_key,
        c.execution_key,
        c.work_queue_id,
        c.invocation_status,
        c.completed_at,
        c.invocation_result,
        c.response_payload
    FROM completed_invocation c;
END;
$$;


ALTER FUNCTION "public"."complete_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text", "p_invocation_result" "text", "p_response_payload" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."complete_automation_work_item"("p_work_queue_id" "text", "p_worker_name" "text", "p_execution_result" "text", "p_execution_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("work_queue_id" "text", "execution_key" "text", "queue_status" "text", "execution_status" "text", "completed_at" timestamp with time zone, "execution_result" "text")
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
BEGIN
    RETURN QUERY
    WITH eligible_item AS (
        SELECT
            q.id AS queue_id,
            q.work_queue_id,
            q.execution_key
        FROM public.platform_automation_work_queue q
        JOIN public.platform_automation_executions e
            ON e.execution_key = q.execution_key
        WHERE q.work_queue_id = p_work_queue_id
          AND q.queue_status = 'claimed'
          AND q.worker_name = p_worker_name
          AND e.execution_status = 'running'
          AND e.environment = q.environment
        FOR UPDATE OF q, e
    ),
    completed_queue AS (
        UPDATE public.platform_automation_work_queue q
        SET
            queue_status = 'completed',
            completed_at = now(),
            failed_at = NULL,
            execution_result = p_execution_result,
            execution_notes = COALESCE(
                p_execution_notes,
                q.execution_notes
            ),
            updated_at = now()
        FROM eligible_item ei
        WHERE q.id = ei.queue_id
        RETURNING
            q.work_queue_id,
            q.execution_key,
            q.queue_status,
            q.completed_at,
            q.execution_result
    ),
    completed_execution AS (
        UPDATE public.platform_automation_executions e
        SET
            execution_status = 'completed',
            completed_at = cq.completed_at,
            failed_at = NULL,
            error_message = NULL,
            retry_eligible = false,
            next_retry_at = NULL,
            escalation_required = false,
            execution_notes = COALESCE(
                p_execution_notes,
                e.execution_notes
            ),
            updated_at = now()
        FROM completed_queue cq
        WHERE e.execution_key = cq.execution_key
          AND e.execution_status = 'running'
        RETURNING
            e.execution_key,
            e.execution_status,
            e.completed_at
    )
    SELECT
        cq.work_queue_id,
        cq.execution_key,
        cq.queue_status,
        ce.execution_status,
        cq.completed_at,
        cq.execution_result
    FROM completed_queue cq
    JOIN completed_execution ce
        ON ce.execution_key = cq.execution_key;
END;
$$;


ALTER FUNCTION "public"."complete_automation_work_item"("p_work_queue_id" "text", "p_worker_name" "text", "p_execution_result" "text", "p_execution_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."complete_customer_operator_action"("p_operator_action_id" "text", "p_completed_by" "text", "p_action_result" "text", "p_completion_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("result_operator_action_id" "text", "result_operator_action_status" "text", "result_completed_by" "text", "result_completed_at" timestamp with time zone, "result_action_result" "text", "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_action public.platform_operator_actions%rowtype;
    v_review public.review_queue%rowtype;
    v_enrollment public.program_enrollments%rowtype;
    v_now timestamptz := now();
begin
    if p_operator_action_id is null
       or btrim(p_operator_action_id) = ''
    then
        raise exception
            'Operator action ID is required.';
    end if;

    if p_completed_by is null
       or btrim(p_completed_by) = ''
    then
        raise exception
            'Completed-by identity is required.';
    end if;

    if p_action_result is null
       or btrim(p_action_result) = ''
    then
        raise exception
            'Action result is required.';
    end if;

    select oa.*
    into v_action
    from public.platform_operator_actions oa
    where oa.operator_action_id =
        upper(btrim(p_operator_action_id))
    for update;

    if not found then
        raise exception
            'Operator action does not exist.';
    end if;

    if v_action.operator_action_status = 'completed' then
        if coalesce(v_action.completed_by, '') <>
           btrim(p_completed_by)
           or coalesce(v_action.action_result, '') <>
              btrim(p_action_result)
        then
            raise exception
                'Completed operator-action replay conflicts with the existing completion.';
        end if;

        return query
        select
            v_action.operator_action_id,
            v_action.operator_action_status,
            v_action.completed_by,
            v_action.completed_at,
            v_action.action_result,
            'existing_completed_operator_action_returned'::text,
            true;

        return;
    end if;

    if v_action.operator_action_status <> 'pending'
       or v_action.completed_by is not null
       or v_action.completed_at is not null
    then
        raise exception
            'Only a clean pending operator action may be completed.';
    end if;

    if v_action.operator_action_type <> 'approval_followup' then
        raise exception
            'Only approval-followup actions are supported by this launch completion function.';
    end if;

    if v_action.source_table <> 'review_queue'
       or v_action.source_record_id is null
    then
        raise exception
            'Operator action must be linked to a review_queue record.';
    end if;

    select rq.*
    into v_review
    from public.review_queue rq
    where rq.id::text = v_action.source_record_id;

    if not found then
        raise exception
            'Linked review does not exist.';
    end if;

    if v_review.status <> 'completed'
       or v_review.decision <> 'approved'
    then
        raise exception
            'Operator action cannot complete until the linked review is completed and approved.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.intake_submission_id = v_review.submission_id
      and pe.environment = v_action.environment
    order by pe.created_at
    limit 1;

    if not found then
        raise exception
            'Linked customer enrollment does not exist.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.intake_status <> 'approved'
       or v_enrollment.deliverable_status <> 'ready'
       or v_enrollment.next_step_key <> '30-DAY-PATH'
    then
        raise exception
            'Customer operational completion prerequisites are not satisfied.';
    end if;

    if not exists (
        select 1
        from public.checkout_policy_acceptances cpa
        where cpa.enrollment_id = v_enrollment.id
          and cpa.environment = v_enrollment.environment
    ) then
        raise exception
            'Customer policy acceptance is required before operational closeout.';
    end if;

    if not exists (
        select 1
        from public.customer_artifact_deliveries cad
        where cad.enrollment_id = v_enrollment.id
          and cad.delivery_status = 'available'
          and cad.customer_visible = true
          and cad.environment = v_enrollment.environment
    ) then
        raise exception
            'A customer-visible available deliverable is required before operational closeout.';
    end if;

    update public.platform_operator_actions oa
    set
        operator_action_status = 'completed',
        completed_by = btrim(p_completed_by),
        completed_at = v_now,
        action_result = btrim(p_action_result),
        action_notes = concat_ws(
            E'\n',
            nullif(oa.action_notes, ''),
            nullif(btrim(p_completion_notes), '')
        ),
        updated_at = v_now
    where oa.id = v_action.id
    returning *
    into v_action;

    return query
    select
        v_action.operator_action_id,
        v_action.operator_action_status,
        v_action.completed_by,
        v_action.completed_at,
        v_action.action_result,
        'operator_action_completed'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."complete_customer_operator_action"("p_operator_action_id" "text", "p_completed_by" "text", "p_action_result" "text", "p_completion_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_direct_partnership_intake"("p_idempotency_key" "text", "p_business_name" "text", "p_contact_name" "text", "p_email" "text", "p_phone" "text" DEFAULT NULL::"text", "p_preferred_contact_method" "text" DEFAULT NULL::"text", "p_website_url" "text" DEFAULT NULL::"text", "p_location_or_service_area" "text" DEFAULT NULL::"text", "p_partnership_type" "text" DEFAULT NULL::"text", "p_partnership_interest" "text" DEFAULT NULL::"text", "p_message" "text" DEFAULT NULL::"text", "p_consent_acknowledged" boolean DEFAULT false, "p_environment" "text" DEFAULT 'test'::"text") RETURNS TABLE("result_organization_id" "uuid", "result_contact_id" "uuid", "result_intake_id" "uuid", "result_submission_id" "text", "processing_result" "text", "result_routing_status" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_idempotency_key text;
    v_business_name text;
    v_contact_name text;
    v_email text;
    v_phone text;
    v_preferred_contact_method text;
    v_website_url text;
    v_location_or_service_area text;
    v_partnership_type text;
    v_partnership_interest text;
    v_message text;
    v_environment text;

    v_namespace constant uuid :=
        '4c0cba74-40f6-5f38-9e94-f01f53550107'::uuid;

    v_organization_id uuid;
    v_contact_id uuid;
    v_intake_id uuid;
    v_submission_id text;

    v_existing_intake public.intake_submissions%rowtype;
begin
    -- --------------------------------------------------------
    -- Normalize and validate required input
    -- --------------------------------------------------------

    v_idempotency_key := nullif(btrim(p_idempotency_key), '');
    v_business_name := nullif(btrim(p_business_name), '');
    v_contact_name := nullif(btrim(p_contact_name), '');
    v_email := nullif(lower(btrim(p_email)), '');
    v_phone := nullif(btrim(p_phone), '');
    v_preferred_contact_method :=
        nullif(btrim(p_preferred_contact_method), '');
    v_website_url := nullif(btrim(p_website_url), '');
    v_location_or_service_area :=
        nullif(btrim(p_location_or_service_area), '');
    v_partnership_type := nullif(btrim(p_partnership_type), '');
    v_partnership_interest :=
        nullif(btrim(p_partnership_interest), '');
    v_message := nullif(btrim(p_message), '');
    v_environment :=
        coalesce(nullif(btrim(p_environment), ''), 'test');

    if v_idempotency_key is null then
        raise exception
            'Partnership intake idempotency key is required.';
    end if;

    if v_business_name is null then
        raise exception
            'Partnership business or organization name is required.';
    end if;

    if v_contact_name is null then
        raise exception
            'Partnership contact name is required.';
    end if;

    if v_email is null then
        raise exception
            'Partnership contact email is required.';
    end if;

    if p_consent_acknowledged is distinct from true then
        raise exception
            'Partnership intake consent must be acknowledged.';
    end if;

    if not exists (
        select 1
        from public.platform_environments pe
        where pe.environment_key = v_environment
    ) then
        raise exception
            'Requested platform environment does not exist.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic identities
    -- --------------------------------------------------------

    v_organization_id :=
        extensions.uuid_generate_v5(
            v_namespace,
            'direct-partnership:' ||
            v_environment || ':' ||
            v_idempotency_key || ':organization'
        );

    v_contact_id :=
        extensions.uuid_generate_v5(
            v_namespace,
            'direct-partnership:' ||
            v_environment || ':' ||
            v_idempotency_key || ':contact'
        );

    v_intake_id :=
        extensions.uuid_generate_v5(
            v_namespace,
            'direct-partnership:' ||
            v_environment || ':' ||
            v_idempotency_key || ':intake'
        );

    v_submission_id :=
        'PARTNER-' ||
        upper(
            substr(
                encode(
                    extensions.digest(
                        v_environment || ':' ||
                        v_idempotency_key,
                        'sha256'
                    ),
                    'hex'
                ),
                1,
                24
            )
        );

    -- --------------------------------------------------------
    -- Serialize matching submissions
    -- --------------------------------------------------------

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'direct_partnership_intake:' ||
            v_environment || ':' ||
            v_idempotency_key,
            0
        )
    );

    -- --------------------------------------------------------
    -- Idempotent replay
    -- --------------------------------------------------------

    select i.*
    into v_existing_intake
    from public.intake_submissions i
    where i.submission_id = v_submission_id;

    if found then
        if v_existing_intake.id <> v_intake_id
           or v_existing_intake.organization_id
                is distinct from v_organization_id
           or v_existing_intake.contact_id
                is distinct from v_contact_id
           or v_existing_intake.business_name
                is distinct from v_business_name
           or v_existing_intake.contact_name
                is distinct from v_contact_name
           or lower(coalesce(v_existing_intake.email, ''))
                is distinct from v_email
           or v_existing_intake.environment
                is distinct from v_environment
           or coalesce(
                v_existing_intake.raw_payload
                    ->> 'partnership_idempotency_key',
                ''
              ) <> v_idempotency_key
        then
            raise exception
                'Partnership intake idempotency key conflicts with an existing submission.';
        end if;

        return query
        select
            v_organization_id,
            v_contact_id,
            v_existing_intake.id,
            v_existing_intake.submission_id,
            'existing_partnership_intake_returned'::text,
            v_existing_intake.routing_status,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- Reject partial deterministic identity collisions
    -- --------------------------------------------------------

    if exists (
        select 1
        from public.organizations o
        where o.id = v_organization_id
    ) then
        raise exception
            'Deterministic partnership organization identity already exists without its intake.';
    end if;

    if exists (
        select 1
        from public.contacts c
        where c.id = v_contact_id
    ) then
        raise exception
            'Deterministic partnership contact identity already exists without its intake.';
    end if;

    if exists (
        select 1
        from public.intake_submissions i
        where i.id = v_intake_id
    ) then
        raise exception
            'Deterministic partnership intake identity already exists under another submission ID.';
    end if;

    -- --------------------------------------------------------
    -- Create organization
    -- --------------------------------------------------------

    insert into public.organizations (
        id,
        business_name,
        website_url,
        location_or_service_area,
        business_stage,
        operating_model,
        created_at,
        updated_at,
        environment
    )
    values (
        v_organization_id,
        v_business_name,
        v_website_url,
        v_location_or_service_area,
        'Partnership prospect',
        'Partner organization',
        now(),
        now(),
        v_environment
    );

    -- --------------------------------------------------------
    -- Create primary partnership contact
    -- --------------------------------------------------------

    insert into public.contacts (
        id,
        organization_id,
        contact_name,
        email,
        phone,
        preferred_contact_method,
        role,
        created_at,
        updated_at,
        environment
    )
    values (
        v_contact_id,
        v_organization_id,
        v_contact_name,
        v_email,
        v_phone,
        v_preferred_contact_method,
        'Primary partnership contact',
        now(),
        now(),
        v_environment
    );

    -- --------------------------------------------------------
    -- Create direct partnership intake
    -- --------------------------------------------------------

    insert into public.intake_submissions (
        id,
        submission_id,
        submitted_at,
        form_version,
        page_url,
        organization_id,
        contact_id,
        business_name,
        contact_name,
        email,
        phone,
        location_or_service_area,
        business_stage,
        path_self_select,
        operating_model,
        primary_concern,
        sharing_level,
        message,
        consent_acknowledged,
        routing_status,
        notes,
        raw_payload,
        created_at,
        updated_at,
        environment
    )
    values (
        v_intake_id,
        v_submission_id,
        now(),
        'direct-partnership-v0.1',
        'internal://direct-partnership-intake',
        v_organization_id,
        v_contact_id,
        v_business_name,
        v_contact_name,
        v_email,
        v_phone,
        v_location_or_service_area,
        'Partnership prospect',
        'Direct Partnership',
        'Partner organization',
        v_partnership_interest,
        'Internal partnership review',
        v_message,
        true,
        'New',
        'Created by create_direct_partnership_intake.',
        jsonb_strip_nulls(
            jsonb_build_object(
                'source',
                'direct_partnership_intake',
                'partnership_idempotency_key',
                v_idempotency_key,
                'partnership_type',
                v_partnership_type,
                'partnership_interest',
                v_partnership_interest,
                'preferred_contact_method',
                v_preferred_contact_method,
                'website_url',
                v_website_url,
                'message',
                v_message,
                'consent_acknowledged',
                true
            )
        ),
        now(),
        now(),
        v_environment
    );

    return query
    select
        v_organization_id,
        v_contact_id,
        v_intake_id,
        v_submission_id,
        'partnership_intake_created'::text,
        'New'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."create_direct_partnership_intake"("p_idempotency_key" "text", "p_business_name" "text", "p_contact_name" "text", "p_email" "text", "p_phone" "text", "p_preferred_contact_method" "text", "p_website_url" "text", "p_location_or_service_area" "text", "p_partnership_type" "text", "p_partnership_interest" "text", "p_message" "text", "p_consent_acknowledged" boolean, "p_environment" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_enrollment_admin_review"("p_enrollment_key" "text") RETURNS TABLE("result_review_id" "text", "result_submission_id" "text", "result_enrollment_key" "text", "processing_result" "text", "result_review_status" "text", "approval_route_ready" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_intake public.intake_submissions%rowtype;
    v_existing_review public.review_queue%rowtype;

    v_review_id text;
    v_processing_result text;
begin
    -- --------------------------------------------------------
    -- Input validation
    -- --------------------------------------------------------

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    -- --------------------------------------------------------
    -- Lock and validate enrollment
    -- --------------------------------------------------------

    select e.*
    into v_enrollment
    from public.program_enrollments e
    where e.enrollment_key =
        upper(btrim(p_enrollment_key))
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    if v_enrollment.program_key <>
       'INVISIBLE-LADDER-30-DAY-AI-READY'
    then
        raise exception
            'Enrollment is not for the supported launch program.';
    end if;

    if v_enrollment.enrollment_status <> 'active' then
        raise exception
            'Enrollment must be active before admin review.';
    end if;

    if v_enrollment.payment_status <> 'verified' then
        raise exception
            'Payment must be verified before admin review.';
    end if;

    if v_enrollment.intake_submission_id is null
       or btrim(v_enrollment.intake_submission_id) = ''
    then
        raise exception
            'Enrollment has no linked intake submission.';
    end if;

    if v_enrollment.intake_status not in (
        'submitted',
        'under_review'
    )
    then
        raise exception
            'Enrollment intake is not ready for admin review.';
    end if;

    -- --------------------------------------------------------
    -- Validate intake and tenant linkage
    -- --------------------------------------------------------

    select i.*
    into v_intake
    from public.intake_submissions i
    where i.submission_id =
        v_enrollment.intake_submission_id;

    if not found then
        raise exception
            'Linked intake submission does not exist.';
    end if;

    if v_intake.organization_id is distinct from
       v_enrollment.organization_id
    then
        raise exception
            'Intake organization does not match enrollment.';
    end if;

    if v_enrollment.primary_contact_id is not null
       and v_intake.contact_id is distinct from
           v_enrollment.primary_contact_id
    then
        raise exception
            'Intake contact does not match enrollment.';
    end if;

    if v_intake.environment is distinct from
       v_enrollment.environment
    then
        raise exception
            'Intake environment does not match enrollment.';
    end if;

    if not exists (
        select 1
        from public.readiness_snapshots rs
        where rs.submission_id =
            v_enrollment.intake_submission_id
    )
    then
        raise exception
            'Readiness snapshot is required before admin review.';
    end if;

    -- --------------------------------------------------------
    -- Idempotent replay by intake submission
    --
    -- This occurs before insertion because multiple controlled
    -- test enrollments can reference the same intake submission.
    -- --------------------------------------------------------

    select r.*
    into v_existing_review
    from public.review_queue r
    where r.submission_id =
        v_enrollment.intake_submission_id;

    if found then
        v_review_id :=
            v_existing_review.review_id;

        v_processing_result :=
            'existing_review_returned';

    else
        -- ----------------------------------------------------
        -- Deterministic readable review business key
        -- ----------------------------------------------------

        v_review_id :=
            'RQ-IL-' ||
            upper(
                trim(
                    both '-'
                    from regexp_replace(
                        v_enrollment.intake_submission_id,
                        '[^A-Za-z0-9]+',
                        '-',
                        'g'
                    )
                )
            );

        insert into public.review_queue (
            review_id,
            submission_id,
            packet_id,
            review_type,
            priority,
            reason,
            owner_or_reviewer,
            status,
            due_date,
            decision,
            decision_date,
            notes,
            environment
        )
        values (
            v_review_id,
            v_enrollment.intake_submission_id,
            null,
            'Initial TUB Review',
            'Normal',
            'Invisible Ladder onboarding intake requires human review before preparation of the Starting Point Report.',
            null,
            'pending',
            current_date + 7,
            null,
            null,
            format(
                'Created by create_enrollment_admin_review for enrollment %s. Review is bound to intake submission %s.',
                v_enrollment.enrollment_key,
                v_enrollment.intake_submission_id
            ),
            v_enrollment.environment
        );

        v_processing_result :=
            'review_created';
    end if;

    -- --------------------------------------------------------
    -- Synchronize the requested enrollment to the review stage.
    --
    -- An existing shared-submission review is still valid for
    -- this enrollment because the review boundary is submission.
    -- --------------------------------------------------------

    update public.program_enrollments e
    set
        intake_status = 'under_review',
        current_step_key = 'ADMIN-REVIEW',
        next_step_key = 'STARTING-POINT-REPORT',

        metadata =
            coalesce(e.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'admin_review_id',
                v_review_id,
                'admin_review_submission_id',
                v_enrollment.intake_submission_id,
                'admin_review_processing_result',
                v_processing_result,
                'admin_review_linked_at',
                now()
            ),

        updated_at = now()

    where e.id = v_enrollment.id;

    return query
    select
        v_review_id,
        v_enrollment.intake_submission_id,
        v_enrollment.enrollment_key,
        v_processing_result,
        'pending'::text,
        true;
end;
$$;


ALTER FUNCTION "public"."create_enrollment_admin_review"("p_enrollment_key" "text") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."create_enrollment_admin_review"("p_enrollment_key" "text") IS 'Creates or returns one pending admin review per linked intake submission for an active, verified Invisible Ladder enrollment. Service-role-only and idempotent by submission_id.';



CREATE OR REPLACE FUNCTION "public"."create_first_tub_d_entry_packet"("p_enrollment_key" "text", "p_created_by" "text") RETURNS TABLE("result_packet_id" "text", "result_submission_id" "text", "result_packet_status" "text", "result_template_key" "text", "result_version_label" "text", "processing_result" "text", "side_effect_count" integer, "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_submission public.intake_submissions%rowtype;
    v_customer_action public.action_queue%rowtype;
    v_template public.tub_templates%rowtype;
    v_version public.tub_template_versions%rowtype;
    v_packet public.tub_entry_packets%rowtype;

    v_packet_id text;
    v_section_count bigint;
    v_question_count bigint;
begin
    -- --------------------------------------------------------
    -- Required inputs
    -- --------------------------------------------------------

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_created_by is null
       or btrim(p_created_by) = ''
    then
        raise exception
            'Created-by identity is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve and validate the eligible enrollment
    -- --------------------------------------------------------

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
          upper(btrim(p_enrollment_key))
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.intake_status <> 'approved'
       or v_enrollment.current_step_key <> '30-DAY-PATH'
       or v_enrollment.next_step_key <> 'SELECT-FIRST-TUB'
       or v_enrollment.progress_percent <> 45.00
    then
        raise exception
            'Enrollment is not at the first-TUB selection gate.';
    end if;

    -- --------------------------------------------------------
    -- Resolve the approved GH-IL-LAUNCH-007 submission
    -- --------------------------------------------------------

    select i.*
    into v_submission
    from public.intake_submissions i
    where i.organization_id =
          v_enrollment.organization_id
      and i.environment =
          v_enrollment.environment
      and i.raw_payload ->> 'enrollment_key' =
          v_enrollment.enrollment_key
      and i.raw_payload ->> 'launch_gate' =
          'GH-IL-LAUNCH-007'
      and i.raw_payload ->> 'source' =
          'guided_action_response'
      and i.raw_payload ->> 'provenance' =
          'authenticated_customer_submission'
      and i.raw_payload ->> 'response_type' =
          'confirm'
      and i.raw_payload ->> 'evidence_state' =
          'no_evidence_yet'
    order by i.submitted_at desc
    limit 1;

    if not found then
        raise exception
            'Approved no-evidence customer confirmation was not found.';
    end if;

    -- --------------------------------------------------------
    -- Confirm the linked customer action was accepted
    -- --------------------------------------------------------

    select aq.*
    into v_customer_action
    from public.action_queue aq
    where aq.action_id =
          v_submission.raw_payload ->> 'action_id';

    if not found then
        raise exception
            'Linked guided action does not exist.';
    end if;

    if v_customer_action.organization_id is distinct from
       v_enrollment.organization_id
       or v_customer_action.environment is distinct from
          v_enrollment.environment
       or v_customer_action.status <> 'Accepted'
       or v_customer_action.metadata ->> 'disposition' <>
          'accepted_no_report_change'
    then
        raise exception
            'Linked guided action is not validly accepted.';
    end if;

    -- --------------------------------------------------------
    -- Resolve the provisional TUB-D definition and version
    -- --------------------------------------------------------

    select t.*
    into v_template
    from public.tub_templates t
    where t.template_key =
          'TUB-D-SOURCE-EVIDENCE-ORGANIZATION';

    if not found then
        raise exception
            'TUB-D template does not exist.';
    end if;

    if v_template.status <> 'Active'
       or v_template.approval_status <>
          'Provisional First-Customer Use'
    then
        raise exception
            'TUB-D template is not approved for provisional use.';
    end if;

    select tv.*
    into v_version
    from public.tub_template_versions tv
    where tv.template_id = v_template.id
      and tv.version_label = 'v0.1';

    if not found then
        raise exception
            'TUB-D version v0.1 does not exist.';
    end if;

    if v_version.version_status <> 'Active'
    then
        raise exception
            'TUB-D version v0.1 is not active.';
    end if;

    select count(*)
    into v_section_count
    from public.tub_sections ts
    where ts.template_version_id = v_version.id
      and ts.status = 'Active'
      and ts.review_required = true;

    select count(*)
    into v_question_count
    from public.tub_questions tq
    join public.tub_sections ts
      on ts.id = tq.section_id
    where ts.template_version_id = v_version.id
      and tq.status = 'Active';

    if v_section_count <> 4
       or v_question_count <> 12
    then
        raise exception
            'TUB-D configuration is incomplete.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic packet identity and replay lock
    -- --------------------------------------------------------

    v_packet_id :=
        'TUBPKT-D-' || v_enrollment.enrollment_key;

    perform pg_advisory_xact_lock(
        hashtextextended(v_packet_id, 0)
    );

    select tep.*
    into v_packet
    from public.tub_entry_packets tep
    where tep.packet_id = v_packet_id;

    -- --------------------------------------------------------
    -- Idempotent replay
    -- --------------------------------------------------------

    if found then
        if v_packet.submission_id <>
           v_submission.submission_id
           or v_packet.packet_status <>
              'draft_pending_review'
           or v_packet.environment is distinct from
              v_enrollment.environment
        then
            raise exception
                'Existing deterministic TUB-D packet is inconsistent.';
        end if;

        return query
        select
            v_packet.packet_id,
            v_packet.submission_id,
            v_packet.packet_status,
            v_template.template_key,
            v_version.version_label,
            'existing_tub_d_packet_returned'::text,
            0,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- Create the organization-specific TUB-D entry packet
    -- --------------------------------------------------------

    insert into public.tub_entry_packets (
        packet_id,
        submission_id,
        business_name,
        contact_name,
        primary_collection_path,
        readiness_outcome,
        business_basics,
        owner_concern,
        operating_model_context,
        public_presence_context,
        digital_ai_context,
        professional_support_context,
        governance_notes,
        missing_context_log,
        carry_forward_summary,
        packet_status,
        reviewer_notes,
        environment
    )
    values (
        v_packet_id,
        v_submission.submission_id,
        v_submission.business_name,
        v_submission.contact_name,

        'TUB-D / Source and Evidence Organization',

        'selected_for_source_evidence_collection',

        concat_ws(
            E'\n',
            'Enrollment: ' || v_enrollment.enrollment_key,
            'Organization: ' ||
                v_enrollment.organization_id::text,
            'Confirmed core profile: yes',
            'Customer confidence: ' ||
                coalesce(
                    v_submission.raw_payload ->> 'confidence',
                    'unknown'
                ),
            'Customer statement: ' ||
                coalesce(
                    v_submission.raw_payload
                        ->> 'customer_statement',
                    v_submission.message,
                    'Not provided'
                )
        ),

        coalesce(
            v_submission.primary_concern,
            'No additional owner concern was recorded.'
        ),

        coalesce(
            v_submission.operating_model,
            'Operating model not provided.'
        ),

        coalesce(
            v_submission.public_presence_status,
            'Public presence status not provided.'
        ),

        coalesce(
            v_submission.digital_ai_status,
            'Digital or AI status not provided.'
        ),

        coalesce(
            v_submission.professional_support_flags,
            'None recorded.'
        ),

        concat_ws(
            E'\n',
            'Launch gate: GH-IL-LAUNCH-008',
            'Selected TUB: ' || v_template.template_key,
            'Template version: ' || v_version.version_label,
            'Selection owner: ' || btrim(p_created_by),
            'Methodology status: provisional first-customer use',
            'Triggering submission: ' ||
                v_submission.submission_id,
            'Triggering action: ' ||
                v_customer_action.action_id,
            'Original Starting Point Report must remain unchanged.',
            'No source may be treated as verified merely because it is listed.',
            'No credentials, passwords, keys, tokens, or private access codes may be stored.'
        ),

        concat_ws(
            E'\n',
            'Customer confirmation evidence state: no_evidence_yet.',
            'Supporting source inventory has not yet been collected.',
            'Source ownership, access, date, confidence, approval state, contradictions, missing sources, and approved uses remain to be established.'
        ),

        concat_ws(
            E'\n',
            'TUB-D has been selected because the core business profile was confirmed and approved without a report change, but no supporting evidence was supplied.',
            'Completion target: a reviewed, versioned Source and Evidence Inventory.',
            'Required configuration: 4 review-required sections and 12 active questions.',
            'Next controlled activity: customer source-and-evidence collection.',
            'CoreFlow may route and track this work but may not silently alter TUB methodology.'
        ),

        'draft_pending_review',

        concat_ws(
            E'\n',
            'Created by ' || btrim(p_created_by) || '.',
            'Awaiting controlled customer source-and-evidence collection.',
            'Do not promote this packet or its contents into governed knowledge before human review.'
        ),

        v_enrollment.environment
    )
    returning *
    into v_packet;

    return query
    select
        v_packet.packet_id,
        v_packet.submission_id,
        v_packet.packet_status,
        v_template.template_key,
        v_version.version_label,
        'tub_d_packet_created'::text,
        1,
        false;
end;
$$;


ALTER FUNCTION "public"."create_first_tub_d_entry_packet"("p_enrollment_key" "text", "p_created_by" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_partnership_intake_review"("p_submission_id" "text") RETURNS TABLE("result_review_id" "text", "result_submission_id" "text", "processing_result" "text", "result_review_status" "text", "approval_route_ready" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_submission_id text;
    v_intake public.intake_submissions%rowtype;
    v_existing_review public.review_queue%rowtype;
    v_review_id text;
    v_created_review public.review_queue%rowtype;
begin
    v_submission_id := nullif(btrim(p_submission_id), '');

    if v_submission_id is null then
        raise exception
            'Partnership intake submission ID is required.';
    end if;

    select i.*
    into v_intake
    from public.intake_submissions i
    where i.submission_id = v_submission_id;

    if not found then
        raise exception
            'Partnership intake submission does not exist.';
    end if;

    if v_intake.path_self_select <> 'Direct Partnership'
       or coalesce(
            v_intake.raw_payload ->> 'source',
            ''
       ) <> 'direct_partnership_intake'
    then
        raise exception
            'Submission is not a direct partnership intake.';
    end if;

    if v_intake.organization_id is null
       or v_intake.contact_id is null
    then
        raise exception
            'Partnership intake is missing organization or contact linkage.';
    end if;

    if v_intake.environment is null then
        raise exception
            'Partnership intake environment is required.';
    end if;

    if not exists (
        select 1
        from public.organizations o
        where o.id = v_intake.organization_id
          and o.environment = v_intake.environment
    ) then
        raise exception
            'Partnership intake organization linkage is invalid.';
    end if;

    if not exists (
        select 1
        from public.contacts c
        where c.id = v_intake.contact_id
          and c.organization_id = v_intake.organization_id
          and c.environment = v_intake.environment
    ) then
        raise exception
            'Partnership intake contact linkage is invalid.';
    end if;

    v_review_id := 'RQ-' || v_intake.submission_id;

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'partnership_intake_review:' ||
            v_intake.submission_id,
            0
        )
    );

    select rq.*
    into v_existing_review
    from public.review_queue rq
    where rq.submission_id = v_intake.submission_id;

    if found then
        if v_existing_review.review_id <> v_review_id
           or v_existing_review.review_type <>
                'Partnership Intake Review'
           or v_existing_review.environment <>
                v_intake.environment
        then
            raise exception
                'Existing partnership review conflicts with the expected review contract.';
        end if;

        return query
        select
            v_existing_review.review_id,
            v_existing_review.submission_id,
            'existing_partnership_review_returned'::text,
            v_existing_review.status,
            v_existing_review.status = 'pending';

        return;
    end if;

    insert into public.review_queue (
        review_id,
        submission_id,
        packet_id,
        created_at,
        review_type,
        priority,
        reason,
        owner_or_reviewer,
        status,
        due_date,
        decision,
        decision_date,
        notes,
        updated_at,
        environment
    )
    values (
        v_review_id,
        v_intake.submission_id,
        null,
        now(),
        'Partnership Intake Review',
        'Normal',
        'Direct partnership intake requires founder review before referral, sponsorship, or partnership follow-up.',
        null,
        'pending',
        current_date + 7,
        null,
        null,
        format(
            'Created by create_partnership_intake_review for direct partnership submission %s.',
            v_intake.submission_id
        ),
        now(),
        v_intake.environment
    )
    returning *
    into v_created_review;

    update public.intake_submissions i
    set
        routing_status = 'Under Review',
        notes = concat_ws(
            E'\n',
            nullif(i.notes, ''),
            format(
                'Partnership review %s created.',
                v_created_review.review_id
            )
        ),
        raw_payload =
            coalesce(i.raw_payload, '{}'::jsonb) ||
            jsonb_build_object(
                'partnership_review_id',
                v_created_review.review_id,
                'partnership_review_status',
                v_created_review.status
            )
    where i.id = v_intake.id;

    return query
    select
        v_created_review.review_id,
        v_created_review.submission_id,
        'partnership_review_created'::text,
        v_created_review.status,
        true;
end;
$$;


ALTER FUNCTION "public"."create_partnership_intake_review"("p_submission_id" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."create_paya_payform_session"("p_enrollment_key" "text", "p_idempotency_key" "text") RETURNS TABLE("result_payment_key" "text", "result_enrollment_key" "text", "processing_result" "text", "transaction_status" "text", "amount" numeric, "currency_code" "text", "payform_url" "text", "expires_at" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'auth', 'vault', 'extensions'
    AS $$
declare
    v_profile_id uuid;
    v_enrollment public.program_enrollments%rowtype;
    v_config public.payment_processor_configurations%rowtype;
    v_prepared record;
    v_payment public.payment_transactions%rowtype;

    v_merchant_config jsonb;
    v_api_config jsonb;

    v_developer_id text;
    v_user_id text;
    v_location_id text;
    v_product_transaction_id text;
    v_user_hash_key text;

    v_timestamp text;
    v_hash_key text;
    v_data_json jsonb;
    v_data_hex text;
    v_payform_url text;
    v_expires_at timestamptz;
begin
    if auth.uid() is null then
        raise exception
            'Authenticated user is required.';
    end if;

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_idempotency_key is null
       or btrim(p_idempotency_key) = ''
    then
        raise exception
            'Idempotency key is required.';
    end if;

    v_profile_id :=
        public.current_platform_user_profile_id();

    if v_profile_id is null then
        raise exception
            'An active platform user profile is required.';
    end if;

    select e.*
    into v_enrollment
    from public.program_enrollments e
    where e.enrollment_key = btrim(p_enrollment_key)
      and e.user_profile_id = v_profile_id;

    if not found then
        raise exception
            'Enrollment does not exist or is not owned by the authenticated user.';
    end if;

    select c.*
    into v_config
    from public.payment_processor_configurations c
    where upper(c.processor_key) = 'PAYA';

    if not found then
        raise exception
            'PAYA processor configuration does not exist.';
    end if;

    if v_config.environment <> 'test' then
        raise exception
            'PayForm generation is restricted to the test environment.';
    end if;

    if v_config.integration_type <> 'hosted_payment' then
        raise exception
            'PAYA is not configured for hosted payment.';
    end if;

    if v_config.external_calls_enabled is not true
       or v_config.hosted_payment_enabled is not true
    then
        raise exception
            'PAYA hosted payment generation is disabled.';
    end if;

    if v_config.hosted_payment_url is null
       or btrim(v_config.hosted_payment_url) = ''
    then
        raise exception
            'PAYA hosted payment URL is not configured.';
    end if;

    if v_config.merchant_identifier_secret_name is null
       or btrim(v_config.merchant_identifier_secret_name) = ''
    then
        raise exception
            'PAYA merchant identifier secret is not configured.';
    end if;

    if v_config.api_credential_secret_name is null
       or btrim(v_config.api_credential_secret_name) = ''
    then
        raise exception
            'PAYA API credential secret is not configured.';
    end if;

    select *
    into v_prepared
    from public.prepare_hosted_payment_attempt(
        btrim(p_enrollment_key),
        btrim(p_idempotency_key)
    );

    select p.*
    into v_payment
    from public.payment_transactions p
    where p.payment_key = v_prepared.result_payment_key
    for update;

    if not found then
        raise exception
            'Prepared payment transaction was not found.';
    end if;

    if v_payment.transaction_status not in (
        'created',
        'pending'
    ) then
        raise exception
            'Payment transaction is not eligible for a PayForm session.';
    end if;

    select ds.decrypted_secret::jsonb
    into v_merchant_config
    from vault.decrypted_secrets ds
    where ds.name =
        v_config.merchant_identifier_secret_name;

    if not found then
        raise exception
            'PAYA merchant identifier secret was not found.';
    end if;

    select ds.decrypted_secret::jsonb
    into v_api_config
    from vault.decrypted_secrets ds
    where ds.name =
        v_config.api_credential_secret_name;

    if not found then
        raise exception
            'PAYA API credential secret was not found.';
    end if;

    v_developer_id :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_merchant_config,
                    'developer_id'
                )
            ),
            ''
        );

    v_user_id :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_merchant_config,
                    'integration_user_id'
                )
            ),
            ''
        );

    v_location_id :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_merchant_config,
                    'location_id'
                )
            ),
            ''
        );

    v_product_transaction_id :=
        coalesce(
            nullif(
                btrim(
                    jsonb_extract_path_text(
                        v_merchant_config,
                        'product_transaction_id'
                    )
                ),
                ''
            ),
            nullif(
                btrim(
                    jsonb_extract_path_text(
                        v_merchant_config,
                        'product_transaction_id_cc'
                    )
                ),
                ''
            )
        );

    v_user_hash_key :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_api_config,
                    'user_hash_key'
                )
            ),
            ''
        );

    if v_developer_id is null
       or v_user_id is null
       or v_location_id is null
       or v_product_transaction_id is null
       or v_user_hash_key is null
    then
        raise exception
            'Required PAYA PayForm configuration is incomplete.';
    end if;

    v_timestamp :=
        floor(
            extract(epoch from clock_timestamp())
        )::bigint::text;

    v_hash_key :=
        encode(
            hmac(
                convert_to(
                    v_user_id || v_timestamp,
                    'UTF8'
                ),
                convert_to(
                    v_user_hash_key,
                    'UTF8'
                ),
                'sha256'
            ),
            'hex'
        );

    v_data_json :=
        jsonb_build_object(
            'transaction',
            jsonb_build_object(
                'payment_method',
                'cc',

                'action',
                'sale',

                'transaction_amount',
                to_char(
                    v_payment.amount,
                    'FM999999990.00'
                ),

                'location_id',
                v_location_id,

                'product_transaction_id',
                v_product_transaction_id,

                'transaction_api_id',
                v_payment.idempotency_key,

                'order_num',
                right(v_payment.payment_key, 32),

                'show_cvv',
                '1'
            )
        );

    v_data_hex :=
        encode(
            convert_to(
                v_data_json::text,
                'UTF8'
            ),
            'hex'
        );

    v_payform_url :=
        v_config.hosted_payment_url
        || '?developer-id='
        || v_developer_id
        || '&hash-key='
        || v_hash_key
        || '&user-id='
        || v_user_id
        || '&timestamp='
        || v_timestamp
        || '&data='
        || v_data_hex;

    v_expires_at :=
        to_timestamp(v_timestamp::double precision)
        + interval '5 minutes';

    update public.payment_transactions p
    set
        transaction_status = case
            when p.transaction_status = 'created'
            then 'pending'
            else p.transaction_status
        end,

        metadata = p.metadata || jsonb_build_object(
            'payform_session_generated_at',
            now(),

            'payform_session_expires_at',
            v_expires_at,

            'external_request_created',
            true,

            'external_call_performed',
            false
        )
    where p.id = v_payment.id
    returning p.*
    into v_payment;

    return query
    select
        v_payment.payment_key,
        v_enrollment.enrollment_key,

        case
            when v_prepared.processing_result =
                 'already_prepared'
            then 'payform_session_regenerated'
            else 'payform_session_created'
        end,

        v_payment.transaction_status,
        v_payment.amount,
        v_payment.currency_code,
        v_payform_url,
        v_expires_at;
end;
$$;


ALTER FUNCTION "public"."create_paya_payform_session"("p_enrollment_key" "text", "p_idempotency_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."current_platform_user_profile_id"() RETURNS "uuid"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'auth'
    AS $$
    select p.id
    from public.platform_user_profiles p
    where p.user_id = auth.uid()
      and p.profile_status = 'active'
    order by p.created_at
    limit 1;
$$;


ALTER FUNCTION "public"."current_platform_user_profile_id"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."current_user_can_administer_organization"("p_organization_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'auth'
    AS $$
    select
        public.current_user_is_platform_admin()
        or exists (
            select 1
            from public.platform_user_profiles p
            join public.organization_memberships m
              on m.user_profile_id = p.id
            join public.platform_roles r
              on r.id = m.role_id
            where p.user_id = auth.uid()
              and p.profile_status = 'active'
              and m.organization_id = p_organization_id
              and m.membership_status = 'active'
              and r.role_status = 'active'
              and r.role_key in (
                  'organization_owner',
                  'organization_admin'
              )
        );
$$;


ALTER FUNCTION "public"."current_user_can_administer_organization"("p_organization_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."current_user_is_active_organization_member"("p_organization_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'auth'
    AS $$
    select exists (
        select 1
        from public.platform_user_profiles p
        join public.organization_memberships m
          on m.user_profile_id = p.id
        join public.platform_roles r
          on r.id = m.role_id
        where p.user_id = auth.uid()
          and p.profile_status = 'active'
          and m.organization_id = p_organization_id
          and m.membership_status = 'active'
          and r.role_status = 'active'
    );
$$;


ALTER FUNCTION "public"."current_user_is_active_organization_member"("p_organization_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."current_user_is_platform_admin"() RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public', 'auth'
    AS $$
    select exists (
        select 1
        from public.platform_user_profiles p
        join public.organization_memberships m
          on m.user_profile_id = p.id
        join public.platform_roles r
          on r.id = m.role_id
        where p.user_id = auth.uid()
          and p.profile_status = 'active'
          and m.membership_status = 'active'
          and r.role_status = 'active'
          and r.role_key = 'platform_admin'
    );
$$;


ALTER FUNCTION "public"."current_user_is_platform_admin"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."dispatch_automation_retry"("p_parent_execution_key" "text", "p_dispatched_by" "text") RETURNS TABLE("parent_execution_key" "text", "child_execution_key" "text", "child_work_queue_id" "text", "child_execution_attempt" integer, "child_execution_status" "text", "child_queue_status" "text", "scheduled_for" timestamp with time zone)
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
#variable_conflict use_column
BEGIN
    RETURN QUERY
    WITH eligible_parent AS (
        SELECT
            e.execution_key,
            e.event_key,
            e.rule_key,
            e.action_key,
            e.source_table,
            e.source_record_id,
            e.source_record_label,
            e.execution_attempt,
            e.retry_policy_key,
            e.environment,
            e.next_retry_at,
            rp.max_attempts
        FROM public.platform_automation_executions e
        JOIN public.platform_automation_retry_policies rp
            ON rp.retry_policy_key = e.retry_policy_key
           AND rp.is_active = true
        WHERE e.execution_key = p_parent_execution_key
          AND e.execution_status = 'failed'
          AND e.retry_eligible = true
          AND e.next_retry_at IS NOT NULL
          AND e.next_retry_at <= now()
          AND e.execution_attempt < rp.max_attempts
          AND NOT EXISTS (
              SELECT 1
              FROM public.platform_automation_executions child
              WHERE child.parent_execution_key = e.execution_key
                AND child.execution_attempt = e.execution_attempt + 1
          )
        FOR UPDATE OF e
    ),
    prepared_retry AS (
        SELECT
            ep.*,
            ep.execution_attempt + 1 AS next_attempt,
            ep.execution_key
                || '-RETRY-'
                || (ep.execution_attempt + 1)::text
                AS child_execution_key,
            'WQ-'
                || ep.execution_key
                || '-RETRY-'
                || (ep.execution_attempt + 1)::text
                AS child_work_queue_id,
            ep.execution_key
                || '-RETRY-IDEMP-'
                || (ep.execution_attempt + 1)::text
                AS child_idempotency_key
        FROM eligible_parent ep
    ),
    inserted_execution AS (
        INSERT INTO public.platform_automation_executions AS new_execution (
            execution_key,
            event_key,
            rule_key,
            action_key,
            source_table,
            source_record_id,
            source_record_label,
            execution_status,
            idempotency_key,
            execution_attempt,
            execution_notes,
            environment,
            retry_policy_key,
            parent_execution_key
        )
        SELECT
            pr.child_execution_key,
            pr.event_key,
            pr.rule_key,
            pr.action_key,
            pr.source_table,
            pr.source_record_id,
            pr.source_record_label,
            'pending',
            pr.child_idempotency_key,
            pr.next_attempt,
            'Retry dispatched from '
                || pr.execution_key
                || ' by '
                || p_dispatched_by,
            pr.environment,
            pr.retry_policy_key,
            pr.execution_key
        FROM prepared_retry pr
        WHERE NOT EXISTS (
            SELECT 1
            FROM public.platform_automation_executions existing
            WHERE existing.execution_key = pr.child_execution_key
               OR existing.idempotency_key = pr.child_idempotency_key
        )
        RETURNING
            new_execution.execution_key,
            new_execution.parent_execution_key,
            new_execution.execution_attempt,
            new_execution.execution_status,
            new_execution.environment
    ),
    inserted_queue AS (
        INSERT INTO public.platform_automation_work_queue AS new_queue (
            work_queue_id,
            execution_key,
            queue_status,
            scheduled_for,
            execution_notes,
            environment
        )
        SELECT
            pr.child_work_queue_id,
            ie.execution_key,
            'queued',
            now(),
            'Retry queue item dispatched from '
                || pr.execution_key
                || ' by '
                || p_dispatched_by,
            ie.environment
        FROM inserted_execution ie
        JOIN prepared_retry pr
            ON pr.execution_key = ie.parent_execution_key
        WHERE NOT EXISTS (
            SELECT 1
            FROM public.platform_automation_work_queue existing
            WHERE existing.work_queue_id = pr.child_work_queue_id
               OR existing.execution_key = ie.execution_key
        )
        RETURNING
            new_queue.work_queue_id,
            new_queue.execution_key,
            new_queue.queue_status,
            new_queue.scheduled_for
    ),
    parent_update AS (
        UPDATE public.platform_automation_executions AS parent
        SET
            retry_eligible = false,
            next_retry_at = NULL,
            execution_notes =
                COALESCE(parent.execution_notes || E'\n', '')
                || 'Retry attempt dispatched by '
                || p_dispatched_by
                || '.',
            updated_at = now()
        FROM inserted_execution ie
        JOIN inserted_queue iq
            ON iq.execution_key = ie.execution_key
        WHERE parent.execution_key = ie.parent_execution_key
          AND parent.execution_status = 'failed'
          AND parent.retry_eligible = true
        RETURNING parent.execution_key
    )
    SELECT
        pu.execution_key,
        ie.execution_key,
        iq.work_queue_id,
        ie.execution_attempt,
        ie.execution_status,
        iq.queue_status,
        iq.scheduled_for
    FROM parent_update pu
    JOIN inserted_execution ie
        ON ie.parent_execution_key = pu.execution_key
    JOIN inserted_queue iq
        ON iq.execution_key = ie.execution_key;
END;
$$;


ALTER FUNCTION "public"."dispatch_automation_retry"("p_parent_execution_key" "text", "p_dispatched_by" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_payment_card_data_exclusion"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
    if public.payment_payload_contains_forbidden_card_data(
        new.raw_request
    ) then
        raise exception
            'PCI boundary violation: raw_request contains prohibited cardholder or sensitive authentication data.';
    end if;

    if public.payment_payload_contains_forbidden_card_data(
        new.raw_response
    ) then
        raise exception
            'PCI boundary violation: raw_response contains prohibited cardholder or sensitive authentication data.';
    end if;

    if public.payment_payload_contains_forbidden_card_data(
        new.raw_callback
    ) then
        raise exception
            'PCI boundary violation: raw_callback contains prohibited cardholder or sensitive authentication data.';
    end if;

    if public.payment_payload_contains_forbidden_card_data(
        new.metadata
    ) then
        raise exception
            'PCI boundary violation: metadata contains prohibited cardholder or sensitive authentication data.';
    end if;

    return new;
end;
$$;


ALTER FUNCTION "public"."enforce_payment_card_data_exclusion"() OWNER TO "postgres";


COMMENT ON FUNCTION "public"."enforce_payment_card_data_exclusion"() IS 'Rejects payment transaction writes containing prohibited cardholder or sensitive authentication data in JSON fields.';



CREATE OR REPLACE FUNCTION "public"."enqueue_review_approval_required"("p_review_id" "text") RETURNS TABLE("result_execution_key" "text", "result_work_queue_id" "text", "processing_result" "text", "result_execution_status" "text", "result_queue_status" "text", "result_scheduled_for" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_review public.review_queue%rowtype;
    v_rule public.platform_automation_rules%rowtype;
    v_action public.platform_automation_actions%rowtype;
    v_existing_execution
        public.platform_automation_executions%rowtype;
    v_existing_queue
        public.platform_automation_work_queue%rowtype;

    v_key_component text;
    v_execution_key text;
    v_work_queue_id text;
    v_idempotency_key text;
    v_source_label text;
    v_scheduled_for timestamptz;
begin
    -- --------------------------------------------------------
    -- Input validation
    -- --------------------------------------------------------

    if p_review_id is null
       or btrim(p_review_id) = ''
    then
        raise exception
            'Review ID is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve review by business key
    -- --------------------------------------------------------

    select r.*
    into v_review
    from public.review_queue r
    where r.review_id = btrim(p_review_id);

    if not found then
        raise exception
            'Review queue record does not exist.';
    end if;

    -- --------------------------------------------------------
    -- Serialize all enqueue attempts for this review.
    --
    -- The transaction-scoped advisory lock prevents concurrent
    -- calls from creating competing execution/queue pairs.
    -- --------------------------------------------------------

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'review_approval_required:' ||
            v_review.id::text,
            0
        )
    );

    -- --------------------------------------------------------
    -- Resolve registered rule and action contract
    -- --------------------------------------------------------

    select r.*
    into v_rule
    from public.platform_automation_rules r
    where r.rule_key =
        'rule_review_approval_required_create_approval_request';

    if not found then
        raise exception
            'Review approval automation rule does not exist.';
    end if;

    select a.*
    into v_action
    from public.platform_automation_actions a
    where a.action_key =
        'create_approval_request';

    if not found then
        raise exception
            'Create approval request automation action does not exist.';
    end if;

    -- --------------------------------------------------------
    -- Existing execution replay check
    --
    -- This is evaluated before checking whether an approval
    -- request now exists. A replay after successful processing
    -- must return the original execution rather than fail.
    -- --------------------------------------------------------

    select e.*
    into v_existing_execution
    from public.platform_automation_executions e
    where e.event_key =
            'review_approval_required'
      and e.rule_key =
            v_rule.rule_key
      and e.action_key =
            v_action.action_key
      and e.source_table =
            'review_queue'
      and e.source_record_id =
            v_review.id::text
    order by e.created_at, e.id
    limit 1;

    if found then
        select q.*
        into v_existing_queue
        from public.platform_automation_work_queue q
        where q.execution_key =
            v_existing_execution.execution_key
        order by q.created_at, q.id
        limit 1;

        if not found then
            raise exception
                'Existing automation execution has no work queue record.';
        end if;

        return query
        select
            v_existing_execution.execution_key,
            v_existing_queue.work_queue_id,
            'existing_enqueue_returned'::text,
            v_existing_execution.execution_status,
            v_existing_queue.queue_status,
            v_existing_queue.scheduled_for;

        return;
    end if;

    -- --------------------------------------------------------
    -- New enqueue eligibility
    -- --------------------------------------------------------

    if v_review.status <> 'pending' then
        raise exception
            'Review must be pending before approval routing.';
    end if;

    if v_review.environment is null
       or btrim(v_review.environment) = ''
    then
        raise exception
            'Review environment is required.';
    end if;

    if v_rule.event_key <>
       'review_approval_required'
    then
        raise exception
            'Automation rule event does not match the required event.';
    end if;

    if v_rule.action_key <>
       'create_approval_request'
    then
        raise exception
            'Automation rule action does not match the required action.';
    end if;

    if v_rule.is_active is distinct from true then
        raise exception
            'Review approval automation rule is inactive.';
    end if;

    if v_action.is_active is distinct from true then
        raise exception
            'Create approval request automation action is inactive.';
    end if;

    if v_rule.environment not in (
        'all',
        v_review.environment
    )
    then
        raise exception
            'Automation rule environment does not match the review.';
    end if;

    if v_action.handler_type <>
       'application_route'
       or v_action.handler_name <>
          'create_approval_request'
    then
        raise exception
            'Create approval request handler contract is invalid.';
    end if;

    if coalesce(
        v_action.handler_configuration
            ->> 'requires_source_table',
        ''
    ) <> 'review_queue'
    then
        raise exception
            'Automation action source-table contract is invalid.';
    end if;

    if coalesce(
        v_action.handler_configuration
            ->> 'requires_review_status',
        ''
    ) <> 'pending'
    then
        raise exception
            'Automation action review-status contract is invalid.';
    end if;

    if exists (
        select 1
        from public.platform_approval_requests ar
        where ar.source_table = 'review_queue'
          and ar.source_record_id =
              v_review.id::text
    )
    then
        raise exception
            'An approval request already exists for this review.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic keys
    --
    -- Review business keys already use uppercase letters,
    -- numbers, and hyphens. The normalization below protects
    -- the execution keys from unexpected punctuation.
    -- --------------------------------------------------------

    v_key_component :=
        upper(
            trim(
                both '-'
                from regexp_replace(
                    v_review.review_id,
                    '[^A-Za-z0-9]+',
                    '-',
                    'g'
                )
            )
        );

    v_execution_key :=
        'EXEC-IL-' ||
        v_key_component ||
        '-CREATE-APPROVAL-REQUEST';

    v_work_queue_id :=
        'WQ-IL-' ||
        v_key_component ||
        '-CREATE-APPROVAL-REQUEST';

    v_idempotency_key :=
        'IDEMP-IL-' ||
        v_key_component ||
        '-CREATE-APPROVAL-REQUEST';

    v_source_label :=
        v_review.review_id ||
        ' - ' ||
        coalesce(
            nullif(btrim(v_review.review_type), ''),
            'Invisible Ladder Admin Review'
        );

    v_scheduled_for := now();

    -- --------------------------------------------------------
    -- Create pending execution
    -- --------------------------------------------------------

    insert into public.platform_automation_executions (
        execution_key,
        event_key,
        rule_key,
        action_key,
        source_table,
        source_record_id,
        source_record_label,
        execution_status,
        idempotency_key,
        execution_attempt,
        execution_notes,
        environment,
        retry_policy_key,
        parent_execution_key
    )
    values (
        v_execution_key,
        'review_approval_required',
        v_rule.rule_key,
        v_action.action_key,
        'review_queue',
        v_review.id::text,
        v_source_label,
        'pending',
        v_idempotency_key,
        1,
        format(
            'Queued by enqueue_review_approval_required for review %s.',
            v_review.review_id
        ),
        v_review.environment,
        v_rule.retry_policy_key,
        null
    );

    -- --------------------------------------------------------
    -- Create queued work item
    -- --------------------------------------------------------

    insert into public.platform_automation_work_queue (
        work_queue_id,
        execution_key,
        queue_status,
        scheduled_for,
        claimed_at,
        claimed_by,
        completed_at,
        failed_at,
        worker_name,
        execution_result,
        execution_notes,
        environment
    )
    values (
        v_work_queue_id,
        v_execution_key,
        'queued',
        v_scheduled_for,
        null,
        null,
        null,
        null,
        null,
        null,
        format(
            'Queued for create_approval_request from review %s.',
            v_review.review_id
        ),
        v_review.environment
    );

    return query
    select
        v_execution_key,
        v_work_queue_id,
        'execution_and_queue_created'::text,
        'pending'::text,
        'queued'::text,
        v_scheduled_for;
end;
$$;


ALTER FUNCTION "public"."enqueue_review_approval_required"("p_review_id" "text") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."enqueue_review_approval_required"("p_review_id" "text") IS 'Atomically creates or returns the automation execution and work-queue pair for the registered review_approval_required to create_approval_request route. Service-role-only and idempotent by review source record.';



CREATE OR REPLACE FUNCTION "public"."execute_create_approval_request_handler"("p_invocation_key" "text", "p_worker_name" "text") RETURNS TABLE("result_approval_request_id" "text", "result_source_table" "text", "result_source_record_id" "text", "result_approval_state_key" "text", "processing_result" "text", "side_effect_count" integer)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_invocation record;
    v_review record;
    v_existing
        public.platform_approval_requests%rowtype;

    v_approval_request_id text;
    v_source_record_label text;
begin
    -- --------------------------------------------------------
    -- Input validation
    -- --------------------------------------------------------

    if p_invocation_key is null
       or btrim(p_invocation_key) = ''
    then
        raise exception
            'Invocation key is required.';
    end if;

    if p_worker_name is null
       or btrim(p_worker_name) = ''
    then
        raise exception
            'Worker name is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve and lock the running invocation contract
    -- --------------------------------------------------------

    select
        i.invocation_key,
        i.execution_key,
        i.work_queue_id,
        i.action_key,
        i.handler_type,
        i.handler_name,
        i.handler_configuration,
        i.invocation_status,
        i.invocation_attempt,
        i.idempotency_key as invocation_idempotency_key,
        i.worker_name,
        i.invoked_by,
        i.request_payload,
        i.started_at,
        i.completed_at,
        i.failed_at,
        i.environment,

        e.execution_status,
        e.execution_attempt,
        e.idempotency_key as execution_idempotency_key,
        e.source_table,
        e.source_record_id,
        e.source_record_label,
        e.event_key,
        e.rule_key,

        q.queue_status,
        q.claimed_by,
        q.worker_name as queue_worker_name,
        q.environment as queue_environment

    into v_invocation

    from public.platform_automation_invocations i

    join public.platform_automation_executions e
      on e.execution_key = i.execution_key

    join public.platform_automation_work_queue q
      on q.work_queue_id = i.work_queue_id
     and q.execution_key = i.execution_key

    where i.invocation_key =
            btrim(p_invocation_key)

    for update of i;

    if not found then
        raise exception
            'Automation invocation was not found.';
    end if;

    -- --------------------------------------------------------
    -- Validate invocation lifecycle
    -- --------------------------------------------------------

    if v_invocation.invocation_status <> 'running'
       or v_invocation.started_at is null
       or v_invocation.completed_at is not null
       or v_invocation.failed_at is not null
    then
        raise exception
            'Invocation must be running and incomplete.';
    end if;

    if v_invocation.worker_name <>
       btrim(p_worker_name)
    then
        raise exception
            'Invocation worker ownership does not match.';
    end if;

    if v_invocation.execution_status <> 'running' then
        raise exception
            'Linked execution must be running.';
    end if;

    if v_invocation.queue_status <> 'claimed' then
        raise exception
            'Linked work item must be claimed.';
    end if;

    if v_invocation.queue_worker_name <>
       btrim(p_worker_name)
    then
        raise exception
            'Queue worker ownership does not match.';
    end if;

    if v_invocation.environment
       is distinct from v_invocation.queue_environment
    then
        raise exception
            'Invocation and queue environments do not match.';
    end if;

    -- --------------------------------------------------------
    -- Validate registered route contract
    -- --------------------------------------------------------

    if v_invocation.source_table <>
       'review_queue'
    then
        raise exception
            'create_approval_request requires review_queue source.';
    end if;

    if v_invocation.event_key <>
       'review_approval_required'
    then
        raise exception
            'Unexpected automation event.';
    end if;

    if v_invocation.rule_key <>
       'rule_review_approval_required_create_approval_request'
    then
        raise exception
            'Unexpected automation rule.';
    end if;

    if v_invocation.action_key <>
       'create_approval_request'
    then
        raise exception
            'Unexpected automation action.';
    end if;

    if v_invocation.handler_type <>
       'application_route'
       or v_invocation.handler_name <>
          'create_approval_request'
    then
        raise exception
            'Unexpected invocation handler.';
    end if;

    if v_invocation.handler_configuration
           ->> 'target_table'
       <> 'platform_approval_requests'
    then
        raise exception
            'Handler target table is invalid.';
    end if;

    if v_invocation.handler_configuration
           ->> 'requires_source_table'
       <> 'review_queue'
    then
        raise exception
            'Handler source-table contract is invalid.';
    end if;

    if v_invocation.handler_configuration
           ->> 'initial_approval_state'
       <> 'pending_approval'
    then
        raise exception
            'Handler initial approval state is invalid.';
    end if;

    -- --------------------------------------------------------
    -- Resolve and lock the pending review
    -- --------------------------------------------------------

    select
        r.id,
        r.review_id,
        r.status,
        r.review_type,
        r.priority,
        r.submission_id,
        r.environment
    into v_review
    from public.review_queue r
    where r.id::text =
        v_invocation.source_record_id
    for update;

    if not found then
        raise exception
            'Source review_queue record was not found.';
    end if;

    if v_review.status <> 'pending' then
        raise exception
            'Review must remain pending.';
    end if;

    if v_review.environment
       is distinct from v_invocation.environment
    then
        raise exception
            'Review and invocation environments do not match.';
    end if;

    if v_review.review_type is null
       or btrim(v_review.review_type) = ''
    then
        raise exception
            'Review type is required for approval creation.';
    end if;

    -- --------------------------------------------------------
    -- Serialize by review source
    -- --------------------------------------------------------

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'create_approval_request:' ||
            v_review.id::text,
            0
        )
    );

    -- --------------------------------------------------------
    -- Idempotent replay check
    -- --------------------------------------------------------

    select ar.*
    into v_existing
    from public.platform_approval_requests ar
    where ar.source_table = 'review_queue'
      and ar.source_record_id =
            v_review.id::text
    order by ar.created_at, ar.approval_request_id
    limit 1;

    if found then
        return query
        select
            v_existing.approval_request_id,
            v_existing.source_table,
            v_existing.source_record_id,
            v_existing.approval_state_key,
            'existing_approval_request_returned'::text,
            0;

        return;
    end if;

    -- --------------------------------------------------------
    -- Validate the initial approval state
    -- --------------------------------------------------------

    if not exists (
        select 1
        from public.platform_approval_states s
        where s.approval_state_key =
                'pending_approval'
          and s.is_active = true
          and s.is_terminal = false
          and s.is_approved = false
          and s.is_rejected = false
    ) then
        raise exception
            'Active pending_approval state is unavailable.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic approval identity and label
    -- --------------------------------------------------------

    v_approval_request_id :=
        'APR-' || v_review.review_id;

    v_source_record_label :=
        v_review.review_id ||
        ' - ' ||
        v_review.review_type;

    -- --------------------------------------------------------
    -- Controlled business side effect
    -- --------------------------------------------------------

    insert into public.platform_approval_requests (
        approval_request_id,
        source_table,
        source_record_id,
        source_record_label,
        approval_type,
        approval_state_key,
        requested_by,
        requested_at,
        assigned_to,
        decided_by,
        decided_at,
        decision_notes,
        decision_reason,
        environment
    )
    values (
        v_approval_request_id,
        'review_queue',
        v_review.id::text,
        v_source_record_label,
        v_review.review_type,
        'pending_approval',
        btrim(p_worker_name),
        now(),
        null,
        null,
        null,
        null,
        null,
        v_invocation.environment
    );

    return query
    select
        v_approval_request_id,
        'review_queue'::text,
        v_review.id::text,
        'pending_approval'::text,
        'approval_request_created'::text,
        1;
end;
$$;


ALTER FUNCTION "public"."execute_create_approval_request_handler"("p_invocation_key" "text", "p_worker_name" "text") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."execute_create_approval_request_handler"("p_invocation_key" "text", "p_worker_name" "text") IS 'Executes the registered create_approval_request application route for one running automation invocation. Creates or returns one pending approval request for the linked review_queue source.';



CREATE OR REPLACE FUNCTION "public"."execute_create_operator_action_handler"("p_invocation_key" "text", "p_worker_name" "text") RETURNS TABLE("result_operator_action_id" "text", "result_approval_request_id" "text", "result_operator_action_status" "text", "processing_result" "text", "side_effect_count" integer, "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_invocation record;
    v_approval public.platform_approval_requests%rowtype;
    v_review public.review_queue%rowtype;
    v_existing public.platform_operator_actions%rowtype;
    v_created public.platform_operator_actions%rowtype;

    v_operator_action_id text;
begin
    -- --------------------------------------------------------
    -- Required inputs
    -- --------------------------------------------------------

    if p_invocation_key is null
       or btrim(p_invocation_key) = ''
    then
        raise exception
            'Invocation key is required.';
    end if;

    if p_worker_name is null
       or btrim(p_worker_name) = ''
    then
        raise exception
            'Worker name is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve the running invocation and canonical lifecycle
    -- --------------------------------------------------------

    select
        i.invocation_key,
        i.execution_key,
        i.work_queue_id,
        i.action_key,
        i.handler_type,
        i.handler_name,
        i.handler_configuration,
        i.invocation_status,
        i.invocation_attempt,
        i.worker_name,
        i.environment,

        e.event_key,
        e.rule_key,
        e.action_key as execution_action_key,
        e.source_table,
        e.source_record_id,
        e.execution_status,
        e.environment as execution_environment,

        q.queue_status,
        q.worker_name as queue_worker_name,
        q.environment as queue_environment

    into v_invocation

    from public.platform_automation_invocations i

    join public.platform_automation_executions e
      on e.execution_key = i.execution_key

    join public.platform_automation_work_queue q
      on q.work_queue_id = i.work_queue_id
     and q.execution_key = i.execution_key

    where i.invocation_key =
          btrim(p_invocation_key)

    for update of i;

    if not found then
        raise exception
            'Automation invocation was not found.';
    end if;

    -- --------------------------------------------------------
    -- Lifecycle ownership
    -- --------------------------------------------------------

    if v_invocation.invocation_status <> 'running'
       or v_invocation.worker_name <>
          btrim(p_worker_name)
    then
        raise exception
            'Invocation must be running and owned by the supplied worker.';
    end if;

    if v_invocation.execution_status <> 'running'
       or v_invocation.queue_status <> 'claimed'
       or v_invocation.queue_worker_name <>
          btrim(p_worker_name)
    then
        raise exception
            'Execution and queue must be running, claimed, and worker-owned.';
    end if;

    if v_invocation.environment is distinct from
       v_invocation.execution_environment
       or v_invocation.environment is distinct from
          v_invocation.queue_environment
    then
        raise exception
            'Invocation, execution, and queue environments do not match.';
    end if;

    -- --------------------------------------------------------
    -- Registered Batch 27 route contract
    -- --------------------------------------------------------

    if v_invocation.event_key <> 'approval_approved'
       or v_invocation.rule_key <>
          'rule_approval_approved_create_operator_action'
       or v_invocation.execution_action_key <>
          'create_operator_action'
       or v_invocation.action_key <>
          'create_operator_action'
    then
        raise exception
            'Unexpected create-operator-action route.';
    end if;

    if v_invocation.handler_type <> 'application_route'
       or v_invocation.handler_name <>
          'create_operator_action'
    then
        raise exception
            'Unexpected operator-action handler contract.';
    end if;

    if v_invocation.source_table <>
       'platform_approval_requests'
       or v_invocation.source_record_id is null
    then
        raise exception
            'Operator action requires an approval-request source.';
    end if;

    if coalesce(
        v_invocation.handler_configuration
            ->> 'target_table',
        ''
    ) <> 'platform_operator_actions'
    then
        raise exception
            'Operator-action target-table contract is invalid.';
    end if;

    if coalesce(
        v_invocation.handler_configuration
            ->> 'requires_source_layer',
        ''
    ) <> 'approval_request'
    then
        raise exception
            'Operator-action source-layer contract is invalid.';
    end if;

    if coalesce(
        v_invocation.handler_configuration
            ->> 'requires_approval_state',
        ''
    ) <> 'approved'
    then
        raise exception
            'Operator-action approval-state contract is invalid.';
    end if;

    -- --------------------------------------------------------
    -- Resolve approved request and originating review
    -- --------------------------------------------------------

    select ar.*
    into v_approval
    from public.platform_approval_requests ar
    where ar.approval_request_id =
          v_invocation.source_record_id
    for update;

    if not found then
        raise exception
            'Approval request does not exist.';
    end if;

    if v_approval.approval_state_key <> 'approved'
       or v_approval.decided_by is null
       or v_approval.decided_at is null
       or v_approval.decision_reason <> 'approve'
    then
        raise exception
            'Approval request is not in a valid approved state.';
    end if;

    if v_approval.source_table <> 'review_queue'
       or v_approval.source_record_id is null
    then
        raise exception
            'Approved request does not preserve review lineage.';
    end if;

    if v_approval.environment is distinct from
       v_invocation.environment
    then
        raise exception
            'Approval and invocation environments do not match.';
    end if;

    select rq.*
    into v_review
    from public.review_queue rq
    where rq.id::text =
          v_approval.source_record_id;

    if not found then
        raise exception
            'Originating review does not exist.';
    end if;

    if v_review.environment is distinct from
       v_invocation.environment
    then
        raise exception
            'Review and invocation environments do not match.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic identity and serialization
    -- --------------------------------------------------------

    v_operator_action_id :=
        'OPA-' ||
        v_approval.approval_request_id;

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'create_operator_action:' ||
            v_approval.approval_request_id,
            0
        )
    );

    -- --------------------------------------------------------
    -- Idempotent replay
    -- --------------------------------------------------------

    select oa.*
    into v_existing
    from public.platform_operator_actions oa
    where oa.approval_request_id =
          v_approval.approval_request_id
    order by oa.created_at, oa.operator_action_id
    limit 1;

    if found then
        if v_existing.operator_action_id <>
           v_operator_action_id
           or v_existing.operator_action_type <>
              'approval_followup'
           or v_existing.source_table <>
              'review_queue'
           or v_existing.source_record_id <>
              v_review.id::text
           or v_existing.environment is distinct from
              v_invocation.environment
        then
            raise exception
                'Existing operator action conflicts with the Batch 27 contract.';
        end if;

        return query
        select
            v_existing.operator_action_id,
            v_existing.approval_request_id,
            v_existing.operator_action_status,
            'existing_operator_action_returned'::text,
            0,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- Controlled Batch 27 side effect
    -- --------------------------------------------------------

    insert into public.platform_operator_actions (
        operator_action_id,
        approval_request_id,
        operator_action_type,
        operator_action_status,
        assigned_to,
        source_table,
        source_record_id,
        action_notes,
        environment
    )
    values (
        v_operator_action_id,
        v_approval.approval_request_id,
        'approval_followup',
        'pending',
        'Patrick',
        'review_queue',
        v_review.id::text,
        format(
            'Created by execute_create_operator_action_handler from approved request %s. Review: %s. Submission: %s. Human disposition: accepted with no report change.',
            v_approval.approval_request_id,
            v_review.review_id,
            coalesce(v_review.submission_id, 'not supplied')
        ),
        v_invocation.environment
    )
    returning *
    into v_created;

    return query
    select
        v_created.operator_action_id,
        v_created.approval_request_id,
        v_created.operator_action_status,
        'operator_action_created'::text,
        1,
        false;
end;
$$;


ALTER FUNCTION "public"."execute_create_operator_action_handler"("p_invocation_key" "text", "p_worker_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."fail_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text", "p_error_message" "text", "p_response_payload" "jsonb") RETURNS TABLE("invocation_key" "text", "execution_key" "text", "work_queue_id" "text", "invocation_status" "text", "failed_at" timestamp with time zone, "error_message" "text", "response_payload" "jsonb")
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
BEGIN
    RETURN QUERY
    WITH eligible_invocation AS (
        SELECT
            i.invocation_key
        FROM public.platform_automation_invocations i
        JOIN public.platform_automation_executions e
            ON e.execution_key = i.execution_key
        JOIN public.platform_automation_work_queue q
            ON q.work_queue_id = i.work_queue_id
           AND q.execution_key = i.execution_key
        WHERE i.invocation_key = p_invocation_key
          AND i.worker_name = p_worker_name
          AND i.invocation_status = 'running'
          AND i.started_at IS NOT NULL
          AND i.completed_at IS NULL
          AND i.failed_at IS NULL
          AND e.execution_status = 'running'
          AND q.queue_status = 'claimed'
          AND q.worker_name = p_worker_name
          AND q.environment = i.environment
          AND e.environment = i.environment
        FOR UPDATE OF i
    ),
    failed_invocation AS (
        UPDATE public.platform_automation_invocations i
        SET
            invocation_status = 'failed',
            response_payload = p_response_payload,
            invocation_result = NULL,
            error_message = p_error_message,
            failed_at = now(),
            updated_at = now()
        FROM eligible_invocation eligible
        WHERE i.invocation_key = eligible.invocation_key
        RETURNING
            i.invocation_key,
            i.execution_key,
            i.work_queue_id,
            i.invocation_status,
            i.failed_at,
            i.error_message,
            i.response_payload
    )
    SELECT
        f.invocation_key,
        f.execution_key,
        f.work_queue_id,
        f.invocation_status,
        f.failed_at,
        f.error_message,
        f.response_payload
    FROM failed_invocation f;
END;
$$;


ALTER FUNCTION "public"."fail_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text", "p_error_message" "text", "p_response_payload" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."fail_automation_work_item"("p_work_queue_id" "text", "p_worker_name" "text", "p_error_message" "text", "p_execution_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("work_queue_id" "text", "execution_key" "text", "queue_status" "text", "execution_status" "text", "failed_at" timestamp with time zone, "execution_attempt" integer, "retry_eligible" boolean, "next_retry_at" timestamp with time zone, "escalation_required" boolean)
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
BEGIN
    RETURN QUERY
    WITH eligible_item AS (
        SELECT
            q.id AS queue_id,
            q.work_queue_id,
            q.execution_key,
            e.execution_attempt,
            e.retry_policy_key,
            rp.max_attempts,
            rp.retry_delay_minutes,
            rp.escalation_required_after_max_attempts
        FROM public.platform_automation_work_queue q
        JOIN public.platform_automation_executions e
            ON e.execution_key = q.execution_key
        LEFT JOIN public.platform_automation_retry_policies rp
            ON rp.retry_policy_key = e.retry_policy_key
           AND rp.is_active = true
        WHERE q.work_queue_id = p_work_queue_id
          AND q.queue_status = 'claimed'
          AND q.worker_name = p_worker_name
          AND e.execution_status = 'running'
          AND e.environment = q.environment
        FOR UPDATE OF q, e
    ),
    failed_queue AS (
        UPDATE public.platform_automation_work_queue q
        SET
            queue_status = 'failed',
            failed_at = now(),
            completed_at = NULL,
            execution_result = 'failure',
            execution_notes = COALESCE(
                p_execution_notes,
                q.execution_notes
            ),
            updated_at = now()
        FROM eligible_item ei
        WHERE q.id = ei.queue_id
        RETURNING
            q.work_queue_id,
            q.execution_key,
            q.queue_status,
            q.failed_at
    ),
    failed_execution AS (
        UPDATE public.platform_automation_executions e
        SET
            execution_status = 'failed',
            failed_at = fq.failed_at,
            completed_at = NULL,
            error_message = p_error_message,
            execution_notes = COALESCE(
                p_execution_notes,
                e.execution_notes
            ),
            retry_eligible = CASE
                WHEN ei.retry_policy_key IS NOT NULL
                 AND ei.max_attempts IS NOT NULL
                 AND ei.execution_attempt < ei.max_attempts
                THEN true
                ELSE false
            END,
            next_retry_at = CASE
                WHEN ei.retry_policy_key IS NOT NULL
                 AND ei.max_attempts IS NOT NULL
                 AND ei.execution_attempt < ei.max_attempts
                THEN fq.failed_at
                     + make_interval(
                         mins => COALESCE(
                             ei.retry_delay_minutes,
                             0
                         )
                       )
                ELSE NULL
            END,
            escalation_required = CASE
                WHEN ei.retry_policy_key IS NOT NULL
                 AND ei.max_attempts IS NOT NULL
                 AND ei.execution_attempt >= ei.max_attempts
                 AND COALESCE(
                     ei.escalation_required_after_max_attempts,
                     false
                 ) = true
                THEN true
                ELSE false
            END,
            escalated_at = CASE
                WHEN ei.retry_policy_key IS NOT NULL
                 AND ei.max_attempts IS NOT NULL
                 AND ei.execution_attempt >= ei.max_attempts
                 AND COALESCE(
                     ei.escalation_required_after_max_attempts,
                     false
                 ) = true
                THEN fq.failed_at
                ELSE NULL
            END,
            updated_at = now()
        FROM failed_queue fq
        JOIN eligible_item ei
            ON ei.execution_key = fq.execution_key
        WHERE e.execution_key = fq.execution_key
          AND e.execution_status = 'running'
        RETURNING
            e.execution_key,
            e.execution_status,
            e.execution_attempt,
            e.retry_eligible,
            e.next_retry_at,
            e.escalation_required
    )
    SELECT
        fq.work_queue_id,
        fq.execution_key,
        fq.queue_status,
        fe.execution_status,
        fq.failed_at,
        fe.execution_attempt,
        fe.retry_eligible,
        fe.next_retry_at,
        fe.escalation_required
    FROM failed_queue fq
    JOIN failed_execution fe
        ON fe.execution_key = fq.execution_key;
END;
$$;


ALTER FUNCTION "public"."fail_automation_work_item"("p_work_queue_id" "text", "p_worker_name" "text", "p_error_message" "text", "p_execution_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_first_customer_launch_snapshot"("p_enrollment_key" "text") RETURNS TABLE("enrollment_key" "text", "organization_id" "uuid", "enrollment_status" "text", "enrollment_payment_status" "text", "activated_at" timestamp with time zone, "intake_submission_id" "text", "enrollment_intake_status" "text", "intake_exists" boolean, "intake_submitted_at" timestamp with time zone, "intake_routing_status" "text", "total_delivery_count" bigint, "pending_review_delivery_count" bigint, "available_delivery_count" bigint, "delivered_delivery_count" bigint, "customer_visible_delivery_count" bigint, "launch_classification" "text", "recommended_operator_action" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
begin
    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception 'Enrollment key is required.';
    end if;

    return query
    with enrollment_record as (
        select e.*
        from public.program_enrollments e
        where e.enrollment_key = btrim(p_enrollment_key)
    ),
    intake_record as (
        select i.*
        from public.intake_submissions i
        join enrollment_record e
          on i.submission_id = e.intake_submission_id
        order by i.created_at desc
        limit 1
    ),
    delivery_summary as (
        select
            count(*)::bigint as total_delivery_count,

            count(*) filter (
                where d.delivery_status = 'pending_review'
            )::bigint as pending_review_delivery_count,

            count(*) filter (
                where d.made_available_at is not null
                  and d.revoked_at is null
            )::bigint as available_delivery_count,

            count(*) filter (
                where d.delivered_at is not null
                  and d.revoked_at is null
            )::bigint as delivered_delivery_count,

            count(*) filter (
                where d.customer_visible = true
                  and d.revoked_at is null
            )::bigint as customer_visible_delivery_count

        from public.customer_artifact_deliveries d
        join enrollment_record e
          on e.id = d.enrollment_id
    )
    select
        e.enrollment_key,
        e.organization_id,
        e.enrollment_status,
        e.payment_status,
        e.activated_at,

        e.intake_submission_id,
        e.intake_status,
        (i.id is not null) as intake_exists,
        i.submitted_at,
        i.routing_status,

        ds.total_delivery_count,
        ds.pending_review_delivery_count,
        ds.available_delivery_count,
        ds.delivered_delivery_count,
        ds.customer_visible_delivery_count,

        case
            when e.enrollment_status <> 'active'
              or e.payment_status <> 'verified'
              or e.activated_at is null
            then 'PAYMENT_OR_ACTIVATION_REQUIRED'

            when e.intake_submission_id is null
              or i.id is null
            then 'INTAKE_REQUIRED'

            when ds.pending_review_delivery_count > 0
            then 'DELIVERABLE_REVIEW_REQUIRED'

            when ds.customer_visible_delivery_count > 0
              or ds.available_delivery_count > 0
              or ds.delivered_delivery_count > 0
            then 'CUSTOMER_ACTIVE_DELIVERY_AVAILABLE'

            else 'DELIVERY_BUILD_REQUIRED'
        end as launch_classification,

        case
            when e.enrollment_status <> 'active'
              or e.payment_status <> 'verified'
              or e.activated_at is null
            then
                'Resolve payment or activation before beginning customer delivery.'

            when e.intake_submission_id is null
              or i.id is null
            then
                'Send the customer the Intake and Readiness Assessment and link the completed submission to this enrollment.'

            when ds.pending_review_delivery_count > 0
            then
                'Review and approve the pending customer deliverables before making them visible.'

            when ds.customer_visible_delivery_count > 0
              or ds.available_delivery_count > 0
              or ds.delivered_delivery_count > 0
            then
                'Confirm the customer can access the available deliverables and continue the delivery plan.'

            else
                'Begin building the first approved customer deliverables from the completed intake.'
        end as recommended_operator_action

    from enrollment_record e
    left join intake_record i
      on true
    cross join delivery_summary ds;
end;
$$;


ALTER FUNCTION "public"."get_first_customer_launch_snapshot"("p_enrollment_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_first_customer_payment_readiness"() RETURNS TABLE("check_name" "text", "result" integer, "expected_result" integer, "status" "text", "details" "text")
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$

with checks as (

    select
        'paya_configuration_exists'::text as check_name,
        case
            when exists (
                select 1
                from public.payment_processor_configurations c
                where c.processor_key = 'PAYA'
            )
            then 1 else 0
        end::integer as result,
        1::integer as expected_result,
        'The PAYA processor configuration must exist.'::text as details

    union all

    select
        'paya_test_environment',
        case
            when exists (
                select 1
                from public.payment_processor_configurations c
                where c.processor_key = 'PAYA'
                  and c.environment = 'test'
            )
            then 1 else 0
        end,
        1,
        'The current controlled integration must remain in the test environment.'

    union all

    select
        'hosted_payment_integration_type',
        case
            when exists (
                select 1
                from public.payment_processor_configurations c
                where c.processor_key = 'PAYA'
                  and c.integration_type = 'hosted_payment'
            )
            then 1 else 0
        end,
        1,
        'PAYA must use the hosted-payment integration contract.'

    union all

    select
        'sandbox_execution_gates_enabled',
        case
            when exists (
                select 1
                from public.payment_processor_configurations c
                where c.processor_key = 'PAYA'
                  and c.external_calls_enabled = true
                  and c.hosted_payment_enabled = true
                  and c.webhook_processing_enabled = true
            )
            then 1 else 0
        end,
        1,
        'External calls, hosted payment, and webhook processing must be enabled for controlled sandbox execution.'

    union all

    select
        'required_return_routes_configured',
        case
            when exists (
                select 1
                from public.payment_processor_configurations c
                where c.processor_key = 'PAYA'
                  and nullif(btrim(c.success_return_url), '') is not null
                  and nullif(btrim(c.cancellation_return_url), '') is not null
                  and nullif(btrim(c.failure_return_url), '') is not null
            )
            then 1 else 0
        end,
        1,
        'Success, cancellation, and failure return routes must be configured.'

    union all

    select
        'postback_receiver_configured',
        case
            when exists (
                select 1
                from public.payment_processor_configurations c
                where c.processor_key = 'PAYA'
                  and nullif(
                        btrim(c.webhook_receiver_identifier),
                        ''
                      ) is not null
            )
            then 1 else 0
        end,
        1,
        'The authenticated Paya transaction-postback receiver must be configured.'

    union all

    select
        'active_commercial_policy_exists',
        case
            when exists (
                select 1
                from public.commercial_policy_versions cpv
                where cpv.policy_key =
                    'INVISIBLE-LADDER-COMMERCIAL'
                  and cpv.policy_status = 'active'
                  and cpv.effective_at <= now()
                  and cpv.superseded_at is null
                  and cpv.retired_at is null
                  and cpv.environment = 'test'
            )
            then 1 else 0
        end,
        1,
        'An active commercial policy must be available for checkout acceptance.'

    union all

    select
        'payment_preparation_function_exists',
        case
            when to_regprocedure(
                'public.prepare_hosted_payment_attempt(text,text)'
            ) is not null
            then 1 else 0
        end,
        1,
        'The hosted-payment preparation function must exist.'

    union all

    select
        'payform_session_function_exists',
        case
            when to_regprocedure(
                'public.create_paya_payform_session(text,text)'
            ) is not null
            then 1 else 0
        end,
        1,
        'The authenticated PayForm session function must exist.'

    union all

    select
        'postback_reconciliation_function_exists',
        case
            when to_regprocedure(
                'public.process_paya_transaction_postback(text,integer,jsonb,boolean)'
            ) is not null
            then 1 else 0
        end,
        1,
        'The server-side Paya reconciliation function must exist.'

    union all

    select
        'payment_health_function_exists',
        case
            when to_regprocedure(
                'public.get_payment_operations_health()'
            ) is not null
            then 1 else 0
        end,
        1,
        'The payment operations health function must exist.'

    union all

    select
        'payment_support_function_exists',
        case
            when to_regprocedure(
                'public.get_payment_support_snapshot(text)'
            ) is not null
            then 1 else 0
        end,
        1,
        'The operator payment-support function must exist.'

    union all

    select
        'payment_operations_are_healthy',
        case
            when (
                select h.health_status
                from public.get_payment_operations_health() h
            ) = 'HEALTHY'
            then 1 else 0
        end,
        1,
        'There must be no active payment or automation exceptions.'

    union all

    select
        'no_stale_payment_attempts',
        case
            when not exists (
                select 1
                from public.payment_transactions p
                where p.transaction_status in (
                    'created',
                    'pending'
                )
                  and p.created_at <
                      now() - interval '15 minutes'
            )
            then 1 else 0
        end,
        1,
        'No payment attempt may remain created or pending beyond fifteen minutes.'

    union all

    select
        'no_payment_enrollment_integrity_exceptions',
        case
            when not exists (
                select 1
                from public.v_payment_operations_exceptions v
                where v.exception_type in (
                    'ACTIVE_ENROLLMENT_WITHOUT_VERIFIED_PAYMENT',
                    'VERIFIED_PAYMENT_WITHOUT_ACTIVE_ENROLLMENT',
                    'VERIFIED_PAYMENT_MISSING_PROCESSOR_EVIDENCE',
                    'FAILED_PAYMENT_MISSING_FAILURE_EVIDENCE'
                )
            )
            then 1 else 0
        end,
        1,
        'Payment and enrollment state must remain internally consistent.'
)

select
    check_name,
    result,
    expected_result,
    case
        when result = expected_result then 'PASS'
        else 'FAIL'
    end as status,
    details
from checks;

$$;


ALTER FUNCTION "public"."get_first_customer_payment_readiness"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_first_customer_payment_readiness_summary"() RETURNS TABLE("readiness_status" "text", "passed_check_count" bigint, "failed_check_count" bigint, "total_check_count" bigint, "checked_at" timestamp with time zone)
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$

    select
        case
            when count(*) filter (
                where status = 'FAIL'
            ) > 0
            then 'NOT_READY'

            else 'READY_FOR_CONTROLLED_SANDBOX_REHEARSAL'
        end as readiness_status,

        count(*) filter (
            where status = 'PASS'
        )::bigint as passed_check_count,

        count(*) filter (
            where status = 'FAIL'
        )::bigint as failed_check_count,

        count(*)::bigint as total_check_count,

        now() as checked_at

    from public.get_first_customer_payment_readiness();

$$;


ALTER FUNCTION "public"."get_first_customer_payment_readiness_summary"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_my_current_guided_action"("p_enrollment_key" "text") RETURNS TABLE("result_enrollment_key" "text", "result_organization_id" "uuid", "result_current_step_key" "text", "result_next_step_key" "text", "result_progress_percent" numeric, "result_action_id" "text", "result_action_type" "text", "result_action_title" "text", "result_action_description" "text", "result_action_status" "text", "result_priority" "text", "result_due_at" timestamp with time zone, "result_guided_action_key" "text", "result_expected_evidence_type" "text", "result_created_at" timestamp with time zone)
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'auth'
    AS $$
declare
    v_profile_id uuid;
    v_enrollment public.program_enrollments%rowtype;
    v_current_action_id text;
begin
    -- --------------------------------------------------------
    -- Authentication boundary
    -- --------------------------------------------------------

    if auth.uid() is null then
        raise exception
            'Authenticated user is required.';
    end if;

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    v_profile_id :=
        public.current_platform_user_profile_id();

    if v_profile_id is null then
        raise exception
            'An active platform user profile is required.';
    end if;

    -- --------------------------------------------------------
    -- Enrollment ownership and membership boundary
    -- --------------------------------------------------------

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
          upper(btrim(p_enrollment_key))
      and pe.user_profile_id =
          v_profile_id;

    if not found then
        raise exception
            'Enrollment does not exist or is not owned by the authenticated user.';
    end if;

    if not public.current_user_is_active_organization_member(
        v_enrollment.organization_id
    ) then
        raise exception
            'Active organization membership is required.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.activated_at is null
    then
        raise exception
            'The enrollment is not active and eligible.';
    end if;

    if v_enrollment.current_step_key <>
       '30-DAY-PATH'
    then
        raise exception
            'The enrollment has not entered the 30-Day Path.';
    end if;

    -- --------------------------------------------------------
    -- Resolve generic current pointer with historical fallback
    -- --------------------------------------------------------

    v_current_action_id :=
        coalesce(
            nullif(
                v_enrollment.metadata
                    ->> 'current_guided_action_id',
                ''
            ),
            nullif(
                v_enrollment.metadata
                    ->> 'first_30_day_action_id',
                ''
            )
        );

    if v_current_action_id is null then
        return;
    end if;

    -- --------------------------------------------------------
    -- Return exactly one enrollment-bound safe action
    -- --------------------------------------------------------

    return query
    select
        v_enrollment.enrollment_key,
        v_enrollment.organization_id,
        v_enrollment.current_step_key,
        v_enrollment.next_step_key,
        v_enrollment.progress_percent,

        aq.action_id,
        aq.action_type,
        aq.title,
        aq.description,
        aq.status,
        aq.priority,
        aq.due_at,

        aq.metadata ->> 'guided_action_key',
        aq.metadata ->> 'expected_evidence_type',
        aq.created_at

    from public.action_queue aq
    where aq.organization_id =
          v_enrollment.organization_id

      and aq.environment is not distinct from
          v_enrollment.environment

      and aq.action_type =
          'customer_guided_action'

      and aq.source in (
          'GH-IL-LAUNCH-006',
          'GH-IL-LAUNCH-008'
      )

      and aq.metadata ->> 'enrollment_key' =
          v_enrollment.enrollment_key

      and aq.action_id =
          v_current_action_id

      and aq.status in (
          'Open',
          'Submitted',
          'Under Review',
          'Clarification Requested',
          'Accepted',
          'Returned',
          'Completed'
      )

    order by aq.created_at desc
    limit 1;
end;
$$;


ALTER FUNCTION "public"."get_my_current_guided_action"("p_enrollment_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_payment_integration_readiness"("p_processor_key" "text") RETURNS TABLE("processor_key" "text", "environment" "text", "processor_configuration_exists" boolean, "hosted_payment_endpoint_configured" boolean, "merchant_identifier_secret_exists" boolean, "api_credential_secret_exists" boolean, "webhook_secret_exists" boolean, "notification_url_configured" boolean, "success_return_url_configured" boolean, "cancellation_return_url_configured" boolean, "failure_return_url_configured" boolean, "pci_payload_sanitization_required" boolean, "raw_payload_storage_prohibited" boolean, "browser_redirect_not_payment_authority" boolean, "server_callback_is_payment_authority" boolean, "external_calls_enabled" boolean, "hosted_payment_enabled" boolean, "webhook_processing_enabled" boolean, "ready_for_sandbox_configuration" boolean, "ready_for_sandbox_execution" boolean, "blocking_reasons" "jsonb")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'vault'
    AS $$
declare
    v_config public.payment_processor_configurations%rowtype;

    v_merchant_secret_exists boolean := false;
    v_api_secret_exists boolean := false;
    v_webhook_secret_exists boolean := false;

    v_notification_url_configured boolean := false;
    v_success_url_configured boolean := false;
    v_cancellation_url_configured boolean := false;
    v_failure_url_configured boolean := false;

    v_pci_sanitization_required boolean := false;
    v_raw_payload_prohibited boolean := false;
    v_redirect_not_authority boolean := false;
    v_callback_is_authority boolean := false;

    v_ready_for_configuration boolean := false;
    v_ready_for_execution boolean := false;

    v_blocking_reasons jsonb := '[]'::jsonb;
begin
    if p_processor_key is null
       or btrim(p_processor_key) = ''
    then
        raise exception
            'Processor key is required.';
    end if;

    select c.*
    into v_config
    from public.payment_processor_configurations c
    where c.processor_key = upper(btrim(p_processor_key));

    if not found then
        return query
        select
            upper(btrim(p_processor_key)),
            null::text,

            false,
            false,

            false,
            false,
            false,

            false,
            false,
            false,
            false,

            false,
            false,
            false,
            false,

            false,
            false,
            false,

            false,
            false,

            jsonb_build_array(
                'processor_configuration_missing'
            );

        return;
    end if;

    -- --------------------------------------------------------
    -- Secret-name existence only.
    -- No decrypted values are selected.
    -- --------------------------------------------------------

    select exists (
        select 1
        from vault.secrets s
        where s.name =
            v_config.merchant_identifier_secret_name
    )
    into v_merchant_secret_exists;

    select exists (
        select 1
        from vault.secrets s
        where s.name =
            v_config.api_credential_secret_name
    )
    into v_api_secret_exists;

    select exists (
        select 1
        from vault.secrets s
        where s.name =
            v_config.webhook_secret_name
    )
    into v_webhook_secret_exists;

    -- --------------------------------------------------------
    -- URL readiness
    -- --------------------------------------------------------

    v_notification_url_configured :=
        v_config.webhook_receiver_identifier is not null
        and btrim(v_config.webhook_receiver_identifier) <> '';

    v_success_url_configured :=
        v_config.success_return_url is not null
        and btrim(v_config.success_return_url) <> '';

    v_cancellation_url_configured :=
        v_config.cancellation_return_url is not null
        and btrim(v_config.cancellation_return_url) <> '';

    v_failure_url_configured :=
        v_config.failure_return_url is not null
        and btrim(v_config.failure_return_url) <> '';

    -- --------------------------------------------------------
    -- PCI and payment-authority contract
    -- --------------------------------------------------------

    v_pci_sanitization_required :=
        coalesce(
            (
                v_config.metadata ->>
                'processor_payload_must_be_sanitized'
            )::boolean,
            false
        );

    v_raw_payload_prohibited :=
        not coalesce(
            (
                v_config.metadata ->>
                'raw_processor_payload_storage_allowed'
            )::boolean,
            true
        );

    v_redirect_not_authority :=
        not coalesce(
            (
                v_config.metadata ->>
                'browser_redirect_is_payment_authority'
            )::boolean,
            true
        );

    v_callback_is_authority :=
        v_config.metadata ->> 'payment_result_authority'
            = 'verified_server_callback';

    -- --------------------------------------------------------
    -- Build explicit blocking reasons
    -- --------------------------------------------------------

    if v_config.environment <> 'test' then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'processor_environment_is_not_test'
            );
    end if;

    if v_config.integration_type <> 'hosted_payment' then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'integration_type_is_not_hosted_payment'
            );
    end if;

    if v_config.hosted_payment_url is null
       or btrim(v_config.hosted_payment_url) = ''
    then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'hosted_payment_endpoint_missing'
            );
    end if;

    if not v_merchant_secret_exists then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'merchant_identifier_secret_missing'
            );
    end if;

    if not v_api_secret_exists then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'api_credential_secret_missing'
            );
    end if;

    if not v_webhook_secret_exists then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'webhook_secret_missing'
            );
    end if;

    if not v_notification_url_configured then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'notification_url_missing'
            );
    end if;

    if not v_success_url_configured then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'success_return_url_missing'
            );
    end if;

    if not v_cancellation_url_configured then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'cancellation_return_url_missing'
            );
    end if;

    if not v_failure_url_configured then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'failure_return_url_missing'
            );
    end if;

    if not v_pci_sanitization_required then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'pci_payload_sanitization_not_required'
            );
    end if;

    if not v_raw_payload_prohibited then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'raw_processor_payload_storage_not_prohibited'
            );
    end if;

    if not v_redirect_not_authority then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'browser_redirect_incorrectly_treated_as_payment_authority'
            );
    end if;

    if not v_callback_is_authority then
        v_blocking_reasons :=
            v_blocking_reasons ||
            jsonb_build_array(
                'verified_server_callback_not_payment_authority'
            );
    end if;

    -- --------------------------------------------------------
    -- Readiness decisions
    -- --------------------------------------------------------

    v_ready_for_configuration :=
        v_config.environment = 'test'
        and v_config.integration_type = 'hosted_payment'
        and v_config.hosted_payment_url is not null
        and btrim(v_config.hosted_payment_url) <> ''
        and v_pci_sanitization_required
        and v_raw_payload_prohibited
        and v_redirect_not_authority
        and v_callback_is_authority;

    v_ready_for_execution :=
        v_ready_for_configuration
        and v_merchant_secret_exists
        and v_api_secret_exists
        and v_webhook_secret_exists
        and v_notification_url_configured
        and v_success_url_configured
        and v_cancellation_url_configured
        and v_failure_url_configured
        and v_config.external_calls_enabled
        and v_config.hosted_payment_enabled
        and v_config.webhook_processing_enabled;

    return query
    select
        v_config.processor_key,
        v_config.environment,

        true,
        (
            v_config.hosted_payment_url is not null
            and btrim(v_config.hosted_payment_url) <> ''
        ),

        v_merchant_secret_exists,
        v_api_secret_exists,
        v_webhook_secret_exists,

        v_notification_url_configured,
        v_success_url_configured,
        v_cancellation_url_configured,
        v_failure_url_configured,

        v_pci_sanitization_required,
        v_raw_payload_prohibited,
        v_redirect_not_authority,
        v_callback_is_authority,

        v_config.external_calls_enabled,
        v_config.hosted_payment_enabled,
        v_config.webhook_processing_enabled,

        v_ready_for_configuration,
        v_ready_for_execution,
        v_blocking_reasons;
end;
$$;


ALTER FUNCTION "public"."get_payment_integration_readiness"("p_processor_key" "text") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."get_payment_integration_readiness"("p_processor_key" "text") IS 'Returns non-secret payment integration readiness, explicit blocking reasons, and sandbox execution eligibility.';



CREATE OR REPLACE FUNCTION "public"."get_payment_operations_health"() RETURNS TABLE("health_status" "text", "critical_count" bigint, "high_count" bigint, "medium_count" bigint, "total_exception_count" bigint, "checked_at" timestamp with time zone)
    LANGUAGE "sql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
    select
        case
            when count(*) filter (
                where severity = 'CRITICAL'
            ) > 0
            then 'CRITICAL'

            when count(*) filter (
                where severity = 'HIGH'
            ) > 0
            then 'ATTENTION_REQUIRED'

            when count(*) filter (
                where severity = 'MEDIUM'
            ) > 0
            then 'REVIEW_REQUIRED'

            else 'HEALTHY'
        end as health_status,

        count(*) filter (
            where severity = 'CRITICAL'
        )::bigint as critical_count,

        count(*) filter (
            where severity = 'HIGH'
        )::bigint as high_count,

        count(*) filter (
            where severity = 'MEDIUM'
        )::bigint as medium_count,

        count(*)::bigint as total_exception_count,

        now() as checked_at

    from public.v_payment_operations_exceptions;
$$;


ALTER FUNCTION "public"."get_payment_operations_health"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_payment_processor_secret_readiness"("p_processor_key" "text") RETURNS TABLE("processor_key" "text", "environment" "text", "merchant_identifier_secret_name" "text", "merchant_identifier_secret_exists" boolean, "api_credential_secret_name" "text", "api_credential_secret_exists" boolean, "webhook_secret_name" "text", "webhook_secret_exists" boolean, "all_required_secrets_exist" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'vault'
    AS $$
declare
    v_config public.payment_processor_configurations%rowtype;
    v_merchant_exists boolean;
    v_api_exists boolean;
    v_webhook_exists boolean;
begin
    if p_processor_key is null
       or btrim(p_processor_key) = ''
    then
        raise exception
            'Processor key is required.';
    end if;

    select c.*
    into v_config
    from public.payment_processor_configurations c
    where c.processor_key = upper(btrim(p_processor_key));

    if not found then
        raise exception
            'Payment processor configuration does not exist.';
    end if;

    if v_config.merchant_identifier_secret_name is null
       or btrim(v_config.merchant_identifier_secret_name) = ''
    then
        raise exception
            'Merchant identifier secret name is not configured.';
    end if;

    if v_config.api_credential_secret_name is null
       or btrim(v_config.api_credential_secret_name) = ''
    then
        raise exception
            'API credential secret name is not configured.';
    end if;

    if v_config.webhook_secret_name is null
       or btrim(v_config.webhook_secret_name) = ''
    then
        raise exception
            'Webhook secret name is not configured.';
    end if;

    select exists (
        select 1
        from vault.secrets s
        where s.name =
            v_config.merchant_identifier_secret_name
    )
    into v_merchant_exists;

    select exists (
        select 1
        from vault.secrets s
        where s.name =
            v_config.api_credential_secret_name
    )
    into v_api_exists;

    select exists (
        select 1
        from vault.secrets s
        where s.name =
            v_config.webhook_secret_name
    )
    into v_webhook_exists;

    return query
    select
        v_config.processor_key,
        v_config.environment,
        v_config.merchant_identifier_secret_name,
        v_merchant_exists,
        v_config.api_credential_secret_name,
        v_api_exists,
        v_config.webhook_secret_name,
        v_webhook_exists,
        (
            v_merchant_exists
            and v_api_exists
            and v_webhook_exists
        );
end;
$$;


ALTER FUNCTION "public"."get_payment_processor_secret_readiness"("p_processor_key" "text") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."get_payment_processor_secret_readiness"("p_processor_key" "text") IS 'Reports whether required named Vault secrets exist for a payment processor without returning secret values.';



CREATE OR REPLACE FUNCTION "public"."get_payment_support_snapshot"("p_lookup_value" "text") RETURNS TABLE("payment_key" "text", "idempotency_key" "text", "enrollment_key" "text", "purchase_key" "text", "organization_id" "uuid", "transaction_status" "text", "amount" numeric, "currency_code" "text", "processor_key" "text", "processor_transaction_id" "text", "processor_event_id" "text", "processor_status" "text", "processor_response_code" "text", "processor_response_message" "text", "payment_created_at" timestamp with time zone, "payment_updated_at" timestamp with time zone, "verified_at" timestamp with time zone, "failed_at" timestamp with time zone, "cancelled_at" timestamp with time zone, "refunded_at" timestamp with time zone, "processed_at" timestamp with time zone, "enrollment_status" "text", "enrollment_payment_status" "text", "enrolled_at" timestamp with time zone, "activated_at" timestamp with time zone, "enrollment_cancelled_at" timestamp with time zone, "enrollment_refunded_at" timestamp with time zone, "operational_classification" "text", "recommended_operator_action" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
begin
    if p_lookup_value is null
       or btrim(p_lookup_value) = ''
    then
        raise exception 'A payment, enrollment, idempotency, purchase, or processor transaction identifier is required.';
    end if;

    return query
    select
        p.payment_key,
        p.idempotency_key,
        e.enrollment_key,
        p.purchase_key,
        p.organization_id,
        p.transaction_status,
        p.amount,
        p.currency_code,
        p.processor_key,
        p.processor_transaction_id,
        p.processor_event_id,
        p.processor_status,
        p.processor_response_code,
        p.processor_response_message,
        p.created_at,
        p.updated_at,
        p.verified_at,
        p.failed_at,
        p.cancelled_at,
        p.refunded_at,
        p.processed_at,
        e.enrollment_status,
        e.payment_status,
        e.enrolled_at,
        e.activated_at,
        e.cancelled_at,
        e.refunded_at,

        case
            when p.transaction_status = 'verified'
             and e.enrollment_status = 'active'
             and e.payment_status = 'verified'
             and p.verified_at is not null
             and e.activated_at is not null
            then 'PAYMENT_VERIFIED_AND_ACCESS_ACTIVE'

            when p.transaction_status = 'verified'
             and (
                    e.enrollment_status <> 'active'
                 or e.payment_status <> 'verified'
                 or e.activated_at is null
             )
            then 'PAYMENT_VERIFIED_ACCESS_EXCEPTION'

            when p.transaction_status = 'failed'
            then 'PAYMENT_FAILED'

            when p.transaction_status = 'cancelled'
            then 'PAYMENT_CANCELLED'

            when p.transaction_status = 'refunded'
            then 'PAYMENT_REFUNDED'

            when p.transaction_status in ('created', 'pending')
             and p.created_at < now() - interval '15 minutes'
            then 'PAYMENT_PENDING_TOO_LONG'

            when p.transaction_status in ('created', 'pending')
            then 'PAYMENT_AWAITING_PROCESSOR_RESULT'

            else 'MANUAL_REVIEW_REQUIRED'
        end as operational_classification,

        case
            when p.transaction_status = 'verified'
             and e.enrollment_status = 'active'
             and e.payment_status = 'verified'
             and p.verified_at is not null
             and e.activated_at is not null
            then 'Confirm access with the customer. No payment correction is required.'

            when p.transaction_status = 'verified'
             and (
                    e.enrollment_status <> 'active'
                 or e.payment_status <> 'verified'
                 or e.activated_at is null
             )
            then 'Do not charge again. Escalate the verified-payment activation mismatch immediately.'

            when p.transaction_status = 'failed'
            then 'Explain that the payment was not approved. Generate a new PayForm session only when the customer is ready to retry.'

            when p.transaction_status = 'cancelled'
            then 'Confirm that no successful payment was recorded. Generate a new PayForm session only if the customer wants to continue.'

            when p.transaction_status = 'refunded'
            then 'Confirm refund status and verify that enrollment access reflects the approved refund decision.'

            when p.transaction_status in ('created', 'pending')
             and p.created_at < now() - interval '15 minutes'
            then 'Do not submit the original transaction again blindly. Check the exception report and reconcile provider evidence first.'

            when p.transaction_status in ('created', 'pending')
            then 'Wait for authenticated processor confirmation. Do not activate access from the browser result.'

            else 'Escalate for manual payment and enrollment review.'
        end as recommended_operator_action

    from public.payment_transactions p
    join public.program_enrollments e
      on e.id = p.enrollment_id
    where p.payment_key = btrim(p_lookup_value)
       or p.idempotency_key = btrim(p_lookup_value)
       or p.purchase_key = btrim(p_lookup_value)
       or p.processor_transaction_id = btrim(p_lookup_value)
       or e.enrollment_key = btrim(p_lookup_value)
    order by p.created_at desc;
end;
$$;


ALTER FUNCTION "public"."get_payment_support_snapshot"("p_lookup_value" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."payment_payload_contains_forbidden_card_data"("p_payload" "jsonb") RETURNS boolean
    LANGUAGE "plpgsql" IMMUTABLE
    SET "search_path" TO 'public'
    AS $$
declare
    v_key text;
    v_normalized_key text;
    v_value jsonb;
    v_element jsonb;
begin
    if p_payload is null then
        return false;
    end if;

    if jsonb_typeof(p_payload) = 'object' then
        for v_key, v_value in
            select e.key, e.value
            from jsonb_each(p_payload) e
        loop
            v_normalized_key :=
                regexp_replace(
                    lower(v_key),
                    '[^a-z0-9]',
                    '',
                    'g'
                );

            if v_normalized_key in (
                -- Primary account number / card number
                'pan',
                'primaryaccountnumber',
                'cardnumber',
                'creditcardnumber',
                'debitcardnumber',
                'paymentcardnumber',

                -- Card verification values
                'cvv',
                'cvv2',
                'cvc',
                'cvc2',
                'cid',
                'cardverificationvalue',
                'cardverificationcode',
                'cardsecuritycode',
                'securitycode',

                -- Magnetic-stripe / chip authentication data
                'track1',
                'track2',
                'trackdata',
                'magstripedata',
                'magneticstripedata',
                'chipdata',
                'emvdata',

                -- PIN information
                'pin',
                'pinblock',
                'encryptedpin',
                'personalidentificationnumber',

                -- Full card-entry bundles
                'carddata',
                'carddetails',
                'paymentcarddata',
                'paymentcarddetails',

                -- Expiration data paired with card entry
                'cardexpiration',
                'cardexpirationdate',
                'cardexpiry',
                'cardexpirydate',
                'expirationmonth',
                'expirationyear',
                'expirymonth',
                'expiryyear'
            ) then
                return true;
            end if;

            if jsonb_typeof(v_value) in (
                'object',
                'array'
            ) then
                if public.payment_payload_contains_forbidden_card_data(
                    v_value
                ) then
                    return true;
                end if;
            end if;
        end loop;

        return false;
    end if;

    if jsonb_typeof(p_payload) = 'array' then
        for v_element in
            select a.value
            from jsonb_array_elements(p_payload) a
        loop
            if jsonb_typeof(v_element) in (
                'object',
                'array'
            ) then
                if public.payment_payload_contains_forbidden_card_data(
                    v_element
                ) then
                    return true;
                end if;
            end if;
        end loop;

        return false;
    end if;

    return false;
end;
$$;


ALTER FUNCTION "public"."payment_payload_contains_forbidden_card_data"("p_payload" "jsonb") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."payment_payload_contains_forbidden_card_data"("p_payload" "jsonb") IS 'Returns true when a JSON payload contains prohibited cardholder or sensitive authentication data field names.';



CREATE OR REPLACE FUNCTION "public"."prepare_automation_action_invocation"("p_work_queue_id" "text", "p_worker_name" "text") RETURNS TABLE("work_queue_id" "text", "execution_key" "text", "execution_attempt" integer, "idempotency_key" "text", "parent_execution_key" "text", "environment" "text", "source_table" "text", "source_record_id" "text", "source_record_label" "text", "event_key" "text", "rule_key" "text", "action_key" "text", "handler_type" "text", "handler_name" "text", "handler_configuration" "jsonb", "target_layer" "text", "queue_status" "text", "execution_status" "text", "claimed_by" "text", "worker_name" "text", "context_is_valid" boolean, "handler_is_configured" boolean, "invocation_is_ready" boolean, "readiness_message" "text")
    LANGUAGE "sql" STABLE
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
    SELECT
        q.work_queue_id,
        e.execution_key,
        e.execution_attempt,
        e.idempotency_key,
        e.parent_execution_key,
        e.environment,

        e.source_table,
        e.source_record_id,
        e.source_record_label,

        e.event_key,
        e.rule_key,
        e.action_key,

        a.handler_type,
        a.handler_name,
        a.handler_configuration,
        a.target_layer,

        q.queue_status,
        e.execution_status,
        q.claimed_by,
        q.worker_name,

        (
            q.queue_status = 'claimed'
            AND e.execution_status = 'running'
            AND q.environment = e.environment
            AND ev.is_active = true
            AND r.is_active = true
            AND a.is_active = true
            AND (
                r.environment = 'all'
                OR r.environment = e.environment
            )
        ) AS context_is_valid,

        (
            a.is_active = true
            AND NULLIF(btrim(a.handler_type), '') IS NOT NULL
            AND NULLIF(btrim(a.handler_name), '') IS NOT NULL
        ) AS handler_is_configured,

        (
            q.queue_status = 'claimed'
            AND e.execution_status = 'running'
            AND q.environment = e.environment
            AND ev.is_active = true
            AND r.is_active = true
            AND a.is_active = true
            AND (
                r.environment = 'all'
                OR r.environment = e.environment
            )
            AND NULLIF(btrim(a.handler_type), '') IS NOT NULL
            AND NULLIF(btrim(a.handler_name), '') IS NOT NULL
        ) AS invocation_is_ready,

        CASE
            WHEN q.queue_status <> 'claimed'
                THEN 'Queue item is not claimed.'
            WHEN e.execution_status <> 'running'
                THEN 'Execution is not running.'
            WHEN q.environment IS DISTINCT FROM e.environment
                THEN 'Queue and execution environments do not match.'
            WHEN NOT ev.is_active
                THEN 'Automation event is inactive.'
            WHEN NOT r.is_active
                THEN 'Automation rule is inactive.'
            WHEN NOT a.is_active
                THEN 'Automation action is inactive.'
            WHEN NOT (
                r.environment = 'all'
                OR r.environment = e.environment
            )
                THEN 'Rule environment does not match execution environment.'
            WHEN NULLIF(btrim(a.handler_type), '') IS NULL
                THEN 'Automation action handler type is not configured.'
            WHEN NULLIF(btrim(a.handler_name), '') IS NULL
                THEN 'Automation action handler name is not configured.'
            ELSE
                'Automation action invocation is ready.'
        END AS readiness_message

    FROM public.platform_automation_work_queue q
    JOIN public.platform_automation_executions e
        ON e.execution_key = q.execution_key
    JOIN public.platform_automation_events ev
        ON ev.event_key = e.event_key
    JOIN public.platform_automation_rules r
        ON r.rule_key = e.rule_key
       AND r.event_key = e.event_key
       AND r.action_key = e.action_key
    JOIN public.platform_automation_actions a
        ON a.action_key = e.action_key
    WHERE q.work_queue_id = p_work_queue_id
      AND q.worker_name = p_worker_name;
$$;


ALTER FUNCTION "public"."prepare_automation_action_invocation"("p_work_queue_id" "text", "p_worker_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."prepare_automation_invocation_record"("p_work_queue_id" "text", "p_worker_name" "text", "p_invoked_by" "text") RETURNS TABLE("result_invocation_key" "text", "result_execution_key" "text", "result_work_queue_id" "text", "processing_result" "text", "result_invocation_status" "text", "result_invocation_attempt" integer, "result_worker_name" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_context record;
    v_existing
        public.platform_automation_invocations%rowtype;

    v_invocation_key text;
    v_invocation_idempotency_key text;
    v_request_payload jsonb;
begin
    -- --------------------------------------------------------
    -- Input validation
    -- --------------------------------------------------------

    if p_work_queue_id is null
       or btrim(p_work_queue_id) = ''
    then
        raise exception
            'Work queue ID is required.';
    end if;

    if p_worker_name is null
       or btrim(p_worker_name) = ''
    then
        raise exception
            'Worker name is required.';
    end if;

    if p_invoked_by is null
       or btrim(p_invoked_by) = ''
    then
        raise exception
            'Invoked-by identity is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve established readiness contract
    -- --------------------------------------------------------

    select p.*
    into v_context
    from public.prepare_automation_action_invocation(
        btrim(p_work_queue_id),
        btrim(p_worker_name)
    ) p;

    if not found then
        raise exception
            'No invocation-ready work item exists for the supplied queue and worker.';
    end if;

    -- --------------------------------------------------------
    -- Serialize preparation for the execution attempt
    -- --------------------------------------------------------

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            'automation_invocation:' ||
            v_context.execution_key ||
            ':' ||
            v_context.execution_attempt::text,
            0
        )
    );

    -- --------------------------------------------------------
    -- Idempotent replay check
    -- --------------------------------------------------------

    select i.*
    into v_existing
    from public.platform_automation_invocations i
    where i.execution_key =
            v_context.execution_key
      and i.work_queue_id =
            v_context.work_queue_id
      and i.action_key =
            v_context.action_key
      and i.invocation_attempt =
            v_context.execution_attempt
    order by i.created_at, i.invocation_key
    limit 1;

    if found then
        return query
        select
            v_existing.invocation_key,
            v_existing.execution_key,
            v_existing.work_queue_id,
            'existing_invocation_returned'::text,
            v_existing.invocation_status,
            v_existing.invocation_attempt,
            v_existing.worker_name;

        return;
    end if;

    -- --------------------------------------------------------
    -- New invocation eligibility
    -- --------------------------------------------------------

    if v_context.context_is_valid
       is distinct from true
    then
        raise exception
            'Automation execution context is not valid.';
    end if;

    if v_context.handler_is_configured
       is distinct from true
    then
        raise exception
            'Automation action handler is not configured.';
    end if;

    if v_context.invocation_is_ready
       is distinct from true
    then
        raise exception
            'Automation invocation is not ready: %',
            v_context.readiness_message;
    end if;

    if v_context.queue_status <> 'claimed' then
        raise exception
            'Work queue item must be claimed.';
    end if;

    if v_context.execution_status <> 'running' then
        raise exception
            'Automation execution must be running.';
    end if;

    if v_context.worker_name <>
       btrim(p_worker_name)
    then
        raise exception
            'Worker ownership does not match.';
    end if;

    if v_context.action_key is null
       or v_context.handler_type is null
       or v_context.handler_name is null
    then
        raise exception
            'Invocation handler contract is incomplete.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic invocation identities
    -- --------------------------------------------------------

    v_invocation_key :=
        'INV-' ||
        v_context.execution_key ||
        '-' ||
        lpad(
            v_context.execution_attempt::text,
            3,
            '0'
        );

    v_invocation_idempotency_key :=
        'IDEMP-' ||
        v_context.execution_key ||
        '-INVOKE-' ||
        lpad(
            v_context.execution_attempt::text,
            3,
            '0'
        );

    -- --------------------------------------------------------
    -- Preserve the complete resolved request contract
    -- --------------------------------------------------------

    v_request_payload :=
        jsonb_build_object(
            'work_queue_id',
                v_context.work_queue_id,
            'execution_key',
                v_context.execution_key,
            'execution_attempt',
                v_context.execution_attempt,
            'execution_idempotency_key',
                v_context.idempotency_key,
            'parent_execution_key',
                v_context.parent_execution_key,
            'environment',
                v_context.environment,

            'source_table',
                v_context.source_table,
            'source_record_id',
                v_context.source_record_id,
            'source_record_label',
                v_context.source_record_label,

            'event_key',
                v_context.event_key,
            'rule_key',
                v_context.rule_key,
            'action_key',
                v_context.action_key,

            'handler_type',
                v_context.handler_type,
            'handler_name',
                v_context.handler_name,
            'handler_configuration',
                v_context.handler_configuration,
            'target_layer',
                v_context.target_layer,

            'claimed_by',
                v_context.claimed_by,
            'worker_name',
                v_context.worker_name
        );

    -- --------------------------------------------------------
    -- Create prepared invocation
    -- --------------------------------------------------------

    insert into public.platform_automation_invocations (
        invocation_key,
        execution_key,
        work_queue_id,
        action_key,
        handler_type,
        handler_name,
        handler_configuration,
        invocation_status,
        invocation_attempt,
        idempotency_key,
        worker_name,
        invoked_by,
        request_payload,
        response_payload,
        invocation_result,
        error_message,
        started_at,
        completed_at,
        failed_at,
        environment
    )
    values (
        v_invocation_key,
        v_context.execution_key,
        v_context.work_queue_id,
        v_context.action_key,
        v_context.handler_type,
        v_context.handler_name,
        v_context.handler_configuration,
        'prepared',
        v_context.execution_attempt,
        v_invocation_idempotency_key,
        v_context.worker_name,
        btrim(p_invoked_by),
        v_request_payload,
        null,
        null,
        null,
        null,
        null,
        null,
        v_context.environment
    );

    return query
    select
        v_invocation_key,
        v_context.execution_key,
        v_context.work_queue_id,
        'invocation_prepared'::text,
        'prepared'::text,
        v_context.execution_attempt,
        v_context.worker_name;
end;
$$;


ALTER FUNCTION "public"."prepare_automation_invocation_record"("p_work_queue_id" "text", "p_worker_name" "text", "p_invoked_by" "text") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."prepare_automation_invocation_record"("p_work_queue_id" "text", "p_worker_name" "text", "p_invoked_by" "text") IS 'Creates or returns one deterministic prepared automation invocation for a claimed work item and running execution. Service-role-only and idempotent by execution attempt.';



CREATE OR REPLACE FUNCTION "public"."prepare_hosted_payment_attempt"("p_enrollment_key" "text", "p_idempotency_key" "text") RETURNS TABLE("result_payment_key" "text", "result_enrollment_key" "text", "processing_result" "text", "transaction_status" "text", "amount" numeric, "currency_code" "text", "processor_key" "text", "external_call_authorized" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_existing public.payment_transactions%rowtype;
    v_payment public.payment_transactions%rowtype;
    v_config public.payment_processor_configurations%rowtype;
    v_payment_key text;
begin
    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_idempotency_key is null
       or btrim(p_idempotency_key) = ''
    then
        raise exception
            'Idempotency key is required.';
    end if;

    select e.*
    into v_enrollment
    from public.program_enrollments e
    where e.enrollment_key = btrim(p_enrollment_key)
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    /*
     * Preserve deterministic replay before evaluating whether
     * the enrollment qualifies for a new payment attempt.
     */
    select p.*
    into v_existing
    from public.payment_transactions p
    where p.idempotency_key = btrim(p_idempotency_key);

    if found then
        if v_existing.enrollment_id <> v_enrollment.id
           or v_existing.purchase_key <>
              v_enrollment.purchase_key
           or v_existing.organization_id <>
              v_enrollment.organization_id
           or v_existing.processor_key <> 'PAYA'
           or v_existing.transaction_type <> 'sale'
           or v_existing.amount <>
              v_enrollment.price_amount
           or v_existing.currency_code <>
              v_enrollment.currency_code
        then
            raise exception
                'Idempotency key is already associated with a different payment contract.';
        end if;

        return query
        select
            v_existing.payment_key,
            v_enrollment.enrollment_key,
            'already_prepared'::text,
            v_existing.transaction_status,
            v_existing.amount,
            v_existing.currency_code,
            v_existing.processor_key,
            false;

        return;
    end if;

    if v_enrollment.enrollment_status <> 'pending_payment' then
        raise exception
            'Enrollment is not awaiting payment.';
    end if;

    if v_enrollment.payment_status not in (
        'unpaid',
        'failed'
    ) then
        raise exception
            'Enrollment payment status is not eligible for a new payment attempt.';
    end if;

    if v_enrollment.activated_at is not null then
        raise exception
            'Activated enrollment cannot begin another sale attempt.';
    end if;

    if v_enrollment.price_amount <> 597.00
       and not (
            v_enrollment.environment = 'test'
            
and (
                (
                    v_enrollment.price_amount = 5.00
                    and v_enrollment.metadata
                        @> jsonb_build_object(
                            'controlled_test', true,
                            'paya_official_test_scenario', 'DENY-1500'
                        )
                )
                or
                
(
                    v_enrollment.price_amount = 6.16
                    and v_enrollment.metadata
                        @> jsonb_build_object(
                            'controlled_test', true,
                            'paya_official_test_scenario', 'NSF-1616'
                        )
                )
                or
                
(
                    v_enrollment.price_amount = 6.22
                    and v_enrollment.metadata
                        @> jsonb_build_object(
                            'controlled_test', true,
                            'paya_official_test_scenario', 'CARD-EXPIRED-1622'
                        )
                )
                or
                
(
                    v_enrollment.price_amount = 6.27
                    and v_enrollment.metadata
                        @> jsonb_build_object(
                            'controlled_test', true,
                            'paya_official_test_scenario', 'SYSTEM-ERROR-1627'
                        )
                )
                or
                
(
                    v_enrollment.price_amount = 5.30
                    and v_enrollment.metadata
                        @> jsonb_build_object(
                            'controlled_test', true,
                            'paya_official_test_scenario', 'RETRY-1530'
                        )
                )
                or
                
(
                    v_enrollment.price_amount = 6.01
                    and v_enrollment.metadata
                        @> jsonb_build_object(
                            'controlled_test', true,
                            'paya_official_test_scenario', 'GENERIC-FAIL-1601'
                        )
                )
                or
                
(
                    v_enrollment.price_amount = 8.05
                    and v_enrollment.metadata
                        @> jsonb_build_object(
                            'controlled_test', true,
                            'paya_official_test_scenario', 'DELAY-5-SECONDS'
                        )
                )
                or
                (
                    v_enrollment.price_amount = 8.10
                    and v_enrollment.metadata
                        @> jsonb_build_object(
                            'controlled_test', true,
                            'paya_official_test_scenario', 'TIMEOUT-10-SECONDS'
                        )
                )






            )

       )
    then
        raise exception
            'Enrollment price does not match the frozen MVP offer or an approved PAYA sandbox test scenario.';
    end if;

    if v_enrollment.currency_code <> 'USD' then
        raise exception
            'Enrollment currency does not match the MVP commercial offer.';
    end if;

    /*
     * New hosted-payment preparation requires an immutable
     * acceptance linked to this exact enrollment, organization,
     * profile, purchase, environment, and active policy version.
     */
    if not exists (
        select 1
        from public.checkout_policy_acceptances cpa
        join public.commercial_policy_versions cpv
          on cpv.id = cpa.policy_version_id
        where cpa.enrollment_id = v_enrollment.id
          and cpa.organization_id =
              v_enrollment.organization_id
          and cpa.user_profile_id =
              v_enrollment.user_profile_id
          and cpa.purchase_key =
              v_enrollment.purchase_key
          and cpa.environment =
              v_enrollment.environment
          and cpv.policy_key =
              'INVISIBLE-LADDER-COMMERCIAL'
          and cpv.policy_status = 'active'
          and cpv.effective_at is not null
          and cpv.effective_at <= now()
          and cpv.superseded_at is null
          and cpv.retired_at is null
          and cpv.environment =
              v_enrollment.environment
    ) then
        raise exception
            'Active commercial-policy acceptance is required before payment preparation.';
    end if;

    select c.*
    into v_config
    from public.payment_processor_configurations c
    where c.processor_key = 'PAYA';

    if not found then
        raise exception
            'PAYA processor configuration does not exist.';
    end if;

    if v_config.environment <> 'test' then
        raise exception
            'Hosted payment attempt preparation is currently restricted to the test environment.';
    end if;

    if v_config.integration_type <> 'hosted_payment' then
        raise exception
            'PAYA configuration is not using the hosted payment integration type.';
    end if;

    v_payment_key :=
        'PAY-MVP-L05G-' ||
        upper(
            replace(
                gen_random_uuid()::text,
                '-',
                ''
            )
        );

    insert into public.payment_transactions (
        payment_key,
        idempotency_key,
        enrollment_id,
        purchase_key,
        organization_id,
        processor_key,
        transaction_type,
        transaction_status,
        amount,
        currency_code,
        raw_request,
        raw_response,
        raw_callback,
        metadata,
        environment
    )
    values (
        v_payment_key,
        btrim(p_idempotency_key),
        v_enrollment.id,
        v_enrollment.purchase_key,
        v_enrollment.organization_id,
        'PAYA',
        'sale',
        'created',
        v_enrollment.price_amount,
        v_enrollment.currency_code,

        jsonb_build_object(
            'payment_key',
            v_payment_key,
            'purchase_key',
            v_enrollment.purchase_key,
            'enrollment_key',
            v_enrollment.enrollment_key,
            'organization_id',
            v_enrollment.organization_id,
            'program_key',
            v_enrollment.program_key,
            'program_name',
            v_enrollment.program_name,
            'amount',
            v_enrollment.price_amount,
            'currency_code',
            v_enrollment.currency_code,
            'processor_key',
            'PAYA',
            'integration_type',
            'hosted_payment',
            'commercial_policy_acceptance_required',
            true
        ),

        '{}'::jsonb,
        '{}'::jsonb,

        jsonb_build_object(
            'prepared_by',
            'prepare_hosted_payment_attempt',
            'commercial_policy_acceptance_verified',
            true,
            'external_request_created',
            false,
            'external_call_performed',
            false,
            'processor_configuration_status',
            v_config.configuration_status
        ),

        v_config.environment
    )
    returning *
    into v_payment;

    update public.program_enrollments e
    set
        payment_status = 'pending',
        metadata = e.metadata || jsonb_build_object(
            'current_payment_key',
            v_payment.payment_key,
            'payment_attempt_prepared_at',
            now(),
            'commercial_policy_acceptance_verified',
            true
        )
    where e.id = v_enrollment.id
      and e.enrollment_status = 'pending_payment'
      and e.activated_at is null;

    if not found then
        raise exception
            'Enrollment changed before the payment attempt could be prepared.';
    end if;

    return query
    select
        v_payment.payment_key,
        v_enrollment.enrollment_key,
        'prepared'::text,
        v_payment.transaction_status,
        v_payment.amount,
        v_payment.currency_code,
        v_payment.processor_key,
        false;
end;
$$;


ALTER FUNCTION "public"."prepare_hosted_payment_attempt"("p_enrollment_key" "text", "p_idempotency_key" "text") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."prepare_hosted_payment_attempt"("p_enrollment_key" "text", "p_idempotency_key" "text") IS 'Creates an idempotent internal PAYA hosted-payment sale attempt without performing an external network or payment operation.';



CREATE OR REPLACE FUNCTION "public"."process_paya_transaction_postback"("p_event_type" "text", "p_attempt_number" integer, "p_transaction" "jsonb", "p_validation_only" boolean DEFAULT true) RETURNS TABLE("processing_result" "text", "payment_key" "text", "enrollment_key" "text", "payment_status" "text", "enrollment_status" "text", "processor_transaction_id" "text", "processor_reason_code" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_config public.payment_processor_configurations%rowtype;
    v_payment public.payment_transactions%rowtype;

    v_merchant_config jsonb;
    v_expected_location_id text;
    v_expected_product_transaction_id text;

    v_transaction_id text;
    v_transaction_api_id text;
    v_location_id text;
    v_product_transaction_id text;
    v_payment_method text;
    v_reason_code text;
    v_processor_status text;
    v_response_message text;
    v_event_id text;

    v_transaction_amount numeric;
    v_sanitized_callback jsonb;

    v_success record;
    v_non_success record;
begin
    if p_event_type is null
       or upper(btrim(p_event_type)) not in (
           'CREATE',
           'UPDATE'
       )
    then
        raise exception
            'Unsupported Paya postback event type.';
    end if;

    if p_attempt_number is null
       or p_attempt_number < 1
    then
        raise exception
            'Paya postback attempt number must be at least one.';
    end if;

    if p_transaction is null
       or jsonb_typeof(p_transaction) <> 'object'
    then
        raise exception
            'Paya transaction payload must be a JSON object.';
    end if;

    v_transaction_id :=
        nullif(
            btrim(p_transaction ->> 'id'),
            ''
        );

    v_transaction_api_id :=
        nullif(
            btrim(
                p_transaction ->> 'transaction_api_id'
            ),
            ''
        );

    v_location_id :=
        nullif(
            btrim(
                p_transaction ->> 'location_id'
            ),
            ''
        );

    v_product_transaction_id :=
        nullif(
            btrim(
                p_transaction ->> 'product_transaction_id'
            ),
            ''
        );

    v_payment_method :=
        lower(
            nullif(
                btrim(
                    p_transaction ->> 'payment_method'
                ),
                ''
            )
        );

    v_reason_code :=
        nullif(
            btrim(
                p_transaction ->> 'reason_code_id'
            ),
            ''
        );

    v_processor_status :=
        coalesce(
            nullif(
                btrim(
                    p_transaction ->> 'status_id'
                ),
                ''
            ),
            'unknown'
        );

    v_response_message :=
        left(
            coalesce(
                nullif(
                    btrim(
                        p_transaction ->> 'verbiage'
                    ),
                    ''
                ),
                nullif(
                    btrim(
                        p_transaction ->> 'response_message'
                    ),
                    ''
                ),
                'No processor message supplied.'
            ),
            500
        );

    if v_transaction_id is null then
        raise exception
            'Paya transaction id is required.';
    end if;

    if v_transaction_api_id is null then
        raise exception
            'Paya transaction_api_id is required.';
    end if;

    if v_location_id is null then
        raise exception
            'Paya location_id is required.';
    end if;

    if v_product_transaction_id is null then
        raise exception
            'Paya product_transaction_id is required.';
    end if;

    if v_payment_method is distinct from 'cc' then
        raise exception
            'Only Paya credit-card postbacks are supported in this phase.';
    end if;

    if v_reason_code is null then
        raise exception
            'Paya reason_code_id is required.';
    end if;

    begin
        v_transaction_amount :=
            (p_transaction ->> 'transaction_amount')::numeric;
    exception
        when others then
            raise exception
                'Paya transaction_amount is missing or invalid.';
    end;

    if v_transaction_amount <= 0 then
        raise exception
            'Paya transaction_amount must be greater than zero.';
    end if;

    select c.*
    into v_config
    from public.payment_processor_configurations c
    where upper(c.processor_key) = 'PAYA';

    if not found then
        raise exception
            'PAYA processor configuration does not exist.';
    end if;

    if v_config.environment <> 'test' then
        raise exception
            'Paya postback processing is restricted to the test environment.';
    end if;

    if v_config.integration_type <> 'hosted_payment' then
        raise exception
            'PAYA is not configured for hosted payment processing.';
    end if;

    if v_config.merchant_identifier_secret_name is null
       or btrim(
           v_config.merchant_identifier_secret_name
       ) = ''
    then
        raise exception
            'PAYA merchant identifier secret is not configured.';
    end if;

    select ds.decrypted_secret::jsonb
    into v_merchant_config
    from vault.decrypted_secrets ds
    where ds.name =
        v_config.merchant_identifier_secret_name;

    if not found then
        raise exception
            'PAYA merchant identifier secret was not found.';
    end if;

    v_expected_location_id :=
        coalesce(
            nullif(
                btrim(
                    v_merchant_config ->> 'location_id'
                ),
                ''
            ),
            nullif(
                btrim(
                    v_merchant_config ->> 'paya_location_id'
                ),
                ''
            )
        );

    v_expected_product_transaction_id :=
        coalesce(
            nullif(
                btrim(
                    v_merchant_config
                        ->> 'cc_product_transaction_id'
                ),
                ''
            ),
            nullif(
                btrim(
                    v_merchant_config
                        ->> 'credit_card_product_transaction_id'
                ),
                ''
            ),
            nullif(
                btrim(
                    v_merchant_config
                        ->> 'product_transaction_id'
                ),
                ''
            )
        );

    if v_expected_location_id is null then
        raise exception
            'Expected PAYA Location ID is missing from Vault.';
    end if;

    if v_expected_product_transaction_id is null then
        raise exception
            'Expected PAYA credit-card Product Transaction ID is missing from Vault.';
    end if;

    if v_location_id <> v_expected_location_id then
        raise exception
            'Paya postback Location ID does not match the configured Location.';
    end if;

    if v_product_transaction_id <>
       v_expected_product_transaction_id
    then
        raise exception
            'Paya postback Product Transaction ID does not match the configured credit-card service.';
    end if;

    v_sanitized_callback :=
        jsonb_strip_nulls(
            jsonb_build_object(
                'source',
                'paya_transaction_postback',

                'event_type',
                upper(btrim(p_event_type)),

                'attempt_number',
                p_attempt_number,

                'transaction_id',
                v_transaction_id,

                'transaction_api_id',
                v_transaction_api_id,

                'location_id',
                v_location_id,

                'product_transaction_id',
                v_product_transaction_id,

                'payment_method',
                v_payment_method,

                'transaction_amount',
                v_transaction_amount,

                'status_id',
                p_transaction ->> 'status_id',

                'type_id',
                p_transaction ->> 'type_id',

                'reason_code_id',
                v_reason_code,

                'verbiage',
                v_response_message,

                'created_ts',
                p_transaction ->> 'created_ts',

                'modified_ts',
                p_transaction ->> 'modified_ts',

                'transaction_settlement_status',
                p_transaction
                    ->> 'transaction_settlement_status',

                'settle_date',
                p_transaction ->> 'settle_date',

                'void_date',
                p_transaction ->> 'void_date',

                'return_date',
                p_transaction ->> 'return_date',

                'charge_back_date',
                p_transaction ->> 'charge_back_date'
            )
        );

    if p_validation_only then
        return query
        select
            'validated_only'::text,
            null::text,
            null::text,
            null::text,
            null::text,
            v_transaction_id,
            v_reason_code;

        return;
    end if;

    if v_config.webhook_processing_enabled is not true then
        raise exception
            'PAYA webhook processing is disabled.';
    end if;

    select p.*
    into v_payment
    from public.payment_transactions p
    where p.idempotency_key =
        v_transaction_api_id
    for update;

    if not found then
        raise exception
            'No payment transaction matches the Paya transaction_api_id.';
    end if;

    if v_payment.processor_key <> 'PAYA' then
        raise exception
            'Matched payment is not assigned to PAYA.';
    end if;

    if v_payment.transaction_type <> 'sale' then
        raise exception
            'Matched payment is not a sale transaction.';
    end if;

    if v_payment.environment <> 'test' then
        raise exception
            'Matched payment is not in the test environment.';
    end if;

    if v_payment.currency_code <> 'USD' then
        raise exception
            'Matched payment currency is not USD.';
    end if;

    if v_payment.amount <> v_transaction_amount then
        raise exception
            'Paya transaction amount does not match the prepared payment amount.';
    end if;

    v_event_id :=
        'PAYA-TRANSACTION-' || v_transaction_id;

    if v_reason_code = '1000' then
        select *
        into v_success
        from public.verify_payment_and_activate_enrollment(
            v_payment.idempotency_key,
            v_event_id,
            v_transaction_id,
            v_processor_status,
            v_reason_code,
            v_response_message,
            v_sanitized_callback
        );

        return query
        select
            v_success.processing_result,
            v_success.payment_key,
            v_success.enrollment_key,
            v_success.payment_status,
            v_success.enrollment_status,
            v_transaction_id,
            v_reason_code;

        return;
    end if;

    select *
    into v_non_success
    from public.record_payment_non_success(
        v_payment.idempotency_key,
        'failed',
        v_event_id,
        v_transaction_id,
        v_processor_status,
        v_reason_code,
        v_response_message,
        v_sanitized_callback
    );

    return query
    select
        v_non_success.processing_result,
        v_non_success.result_payment_key,
        null::text,
        v_non_success.enrollment_payment_status,
        v_non_success.enrollment_status_value,
        v_transaction_id,
        v_reason_code;
end;
$$;


ALTER FUNCTION "public"."process_paya_transaction_postback"("p_event_type" "text", "p_attempt_number" integer, "p_transaction" "jsonb", "p_validation_only" boolean) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."publish_revised_starting_point_report_v2"("p_enrollment_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_published_by" "text", "p_publication_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("result_artifact_id" "uuid", "result_artifact_key" "text", "result_previous_version_id" "uuid", "result_previous_version_label" "text", "result_previous_version_status" "text", "result_new_version_id" "uuid", "result_new_version_label" "text", "result_new_version_status" "text", "result_delivery_id" "uuid", "result_delivery_key" "text", "result_delivery_status" "text", "result_customer_visible" boolean, "result_enrollment_key" "text", "result_next_step_key" "text", "result_progress_percent" numeric, "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment
        public.program_enrollments%rowtype;

    v_packet
        public.tub_entry_packets%rowtype;

    v_artifact
        public.platform_artifacts%rowtype;

    v_previous_version
        public.platform_artifact_versions%rowtype;

    v_new_version
        public.platform_artifact_versions%rowtype;

    v_delivery
        public.customer_artifact_deliveries%rowtype;

    v_now timestamptz := now();
    v_artifact_uri text;
    v_checksum text;
    v_notes text;
begin
    -- --------------------------------------------------------
    -- Required inputs
    -- --------------------------------------------------------

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_artifact_uri is null
       or btrim(p_artifact_uri) = ''
    then
        raise exception
            'Version 2 artifact URI is required.';
    end if;

    if p_published_by is null
       or btrim(p_published_by) = ''
    then
        raise exception
            'Published-by identity is required.';
    end if;

    v_artifact_uri :=
        btrim(p_artifact_uri);

    v_checksum :=
        nullif(btrim(p_checksum), '');

    v_notes :=
        nullif(btrim(p_publication_notes), '');

    -- --------------------------------------------------------
    -- Resolve and lock enrollment
    -- --------------------------------------------------------

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
          upper(btrim(p_enrollment_key))
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    if v_enrollment.program_key <>
       'INVISIBLE-LADDER-30-DAY-AI-READY'
       or v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.current_step_key <> '30-DAY-PATH'
    then
        raise exception
            'Enrollment is not an active, eligible Invisible Ladder 30-Day enrollment.';
    end if;

    -- --------------------------------------------------------
    -- Resolve completed TUB-D packet authority
    -- --------------------------------------------------------

    select tep.*
    into v_packet
    from public.tub_entry_packets tep
    where tep.packet_id =
          v_enrollment.metadata
              ->> 'starting_point_report_revision_source_packet_id'
    for update;

    if not found then
        raise exception
            'Authorized TUB-D revision source packet does not exist.';
    end if;

    if v_packet.packet_status <> 'reviewed_complete'
       or v_packet.packet_id <>
          coalesce(
              v_enrollment.metadata
                  ->> 'selected_tub_packet_id',
              ''
          )
       or v_packet.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'TUB-D packet is not authorized for Starting Point Report revision.';
    end if;

    -- --------------------------------------------------------
    -- Resolve artifact and current version
    -- --------------------------------------------------------

    select pa.*
    into v_artifact
    from public.platform_artifacts pa
    where pa.id =
          (
              v_enrollment.metadata
                  ->> 'starting_point_report_current_artifact_id'
          )::uuid
    for update;

    if not found then
        raise exception
            'Current Starting Point Report artifact does not exist.';
    end if;

    if v_artifact.artifact_type <>
       'starting_point_report'
       or v_artifact.artifact_status <> 'active'
       or v_artifact.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'Starting Point Report artifact contract is invalid.';
    end if;

    select pav.*
    into v_previous_version
    from public.platform_artifact_versions pav
    where pav.artifact_id =
          v_artifact.id
      and pav.is_current = true
    for update;

    if not found then
        raise exception
            'Starting Point Report has no current version.';
    end if;

    if v_previous_version.version_status <> 'current'
       or v_previous_version.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'Current Starting Point Report version contract is invalid.';
    end if;

    -- --------------------------------------------------------
    -- Resolve the single existing delivery authorization
    -- --------------------------------------------------------

    select cad.*
    into v_delivery
    from public.customer_artifact_deliveries cad
    where cad.enrollment_id =
          v_enrollment.id
      and cad.organization_id =
          v_enrollment.organization_id
      and cad.artifact_id =
          v_artifact.id
      and cad.delivery_type =
          'starting_point_report'
      and cad.environment =
          v_enrollment.environment
    for update;

    if not found then
        raise exception
            'Starting Point Report delivery authorization does not exist.';
    end if;

    if v_delivery.delivery_status not in (
           'available',
           'delivered'
       )
       or v_delivery.customer_visible is not true
       or v_delivery.revoked_at is not null
       or v_delivery.artifact_version_id <>
          v_previous_version.id
    then
        raise exception
            'Current Starting Point Report delivery contract is invalid.';
    end if;

    -- --------------------------------------------------------
    -- Idempotent Version 2 replay
    -- --------------------------------------------------------

    select pav.*
    into v_new_version
    from public.platform_artifact_versions pav
    where pav.artifact_id =
          v_artifact.id
      and pav.version_label = '2';

    if found then
        if v_new_version.version_status <> 'current'
           or v_new_version.is_current is not true
           or coalesce(v_new_version.artifact_uri, '') <>
              v_artifact_uri
           or coalesce(v_new_version.checksum, '') <>
              coalesce(v_checksum, '')
           or v_delivery.artifact_version_id <>
              v_new_version.id
           or v_artifact.version_label <> '2'
           or coalesce(v_artifact.artifact_uri, '') <>
              v_artifact_uri
           or v_enrollment.next_step_key <>
              'VERIFY-REVISED-REPORT-ACCESS'
           or v_enrollment.progress_percent < 70
        then
            raise exception
                'Existing Version 2 publication state conflicts with this replay.';
        end if;

        select pav.*
        into v_previous_version
        from public.platform_artifact_versions pav
        where pav.artifact_id =
              v_artifact.id
          and pav.version_label = '1';

        if not found
           or v_previous_version.version_status <>
              'superseded'
           or v_previous_version.is_current is not false
        then
            raise exception
                'Version 1 historical state is inconsistent.';
        end if;

        return query
        select
            v_artifact.id,
            v_artifact.artifact_key,
            v_previous_version.id,
            v_previous_version.version_label,
            v_previous_version.version_status,
            v_new_version.id,
            v_new_version.version_label,
            v_new_version.version_status,
            v_delivery.id,
            v_delivery.delivery_key,
            v_delivery.delivery_status,
            v_delivery.customer_visible,
            v_enrollment.enrollment_key,
            v_enrollment.next_step_key,
            v_enrollment.progress_percent,
            'existing_revised_starting_point_report_v2_returned'::text,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- First-publication eligibility
    -- --------------------------------------------------------

    if v_enrollment.next_step_key <>
       'REVISE-STARTING-POINT-REPORT'
       or v_enrollment.progress_percent <> 65.00
       or coalesce(
              v_enrollment.metadata
                  ->> 'starting_point_report_revision_required',
              ''
          ) <> 'true'
       or coalesce(
              v_enrollment.metadata
                  ->> 'tub_d_inventory_review_status',
              ''
          ) <> 'completed'
       or coalesce(
              v_enrollment.metadata
                  ->> 'tub_d_inventory_review_decision',
              ''
          ) <> 'approved'
    then
        raise exception
            'Enrollment is not authorized for Version 2 publication.';
    end if;

    if v_previous_version.version_label <> '1'
       or v_delivery.artifact_version_id <>
          v_previous_version.id
    then
        raise exception
            'Version 1 is not the expected current publication baseline.';
    end if;

    -- --------------------------------------------------------
    -- Supersede Version 1 before creating the new current row
    -- --------------------------------------------------------

    update public.platform_artifact_versions pav
    set
        version_status =
            'superseded',

        is_current =
            false,

        updated_at =
            v_now

    where pav.id =
          v_previous_version.id
    returning *
    into v_previous_version;

    -- --------------------------------------------------------
    -- Create Version 2
    -- --------------------------------------------------------

    insert into public.platform_artifact_versions (
        artifact_id,
        version_label,
        version_status,
        is_current,
        artifact_uri,
        checksum,
        release_id,
        created_by,
        environment
    )
    values (
        v_artifact.id,
        '2',
        'current',
        true,
        v_artifact_uri,
        v_checksum,
        null,
        btrim(p_published_by),
        v_enrollment.environment
    )
    returning *
    into v_new_version;

    -- --------------------------------------------------------
    -- Advance artifact authority to Version 2
    -- --------------------------------------------------------

    update public.platform_artifacts pa
    set
        artifact_uri =
            v_artifact_uri,

        storage_provider =
            'external_uri',

        version_label =
            '2',

        checksum =
            v_checksum,

        updated_at =
            v_now

    where pa.id =
          v_artifact.id
    returning *
    into v_artifact;

    -- --------------------------------------------------------
    -- Repoint the existing customer delivery without creating
    -- a duplicate delivery authorization
    -- --------------------------------------------------------

    update public.customer_artifact_deliveries cad
    set
        artifact_version_id =
            v_new_version.id,

        delivery_status =
            'available',

        customer_visible =
            true,

        approved_by =
            btrim(p_published_by),

        approved_at =
            v_now,

        made_available_at =
            v_now,

        replaced_at =
            v_now,

        notes =
            concat_ws(
                E'\n',
                nullif(cad.notes, ''),
                'Starting Point Report delivery advanced from Version 1 to Version 2.',
                nullif(v_notes, '')
            ),

        metadata =
            coalesce(cad.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'previous_artifact_version_id',
                v_previous_version.id,

                'previous_version_label',
                v_previous_version.version_label,

                'current_artifact_version_id',
                v_new_version.id,

                'current_version_label',
                v_new_version.version_label,

                'version_2_artifact_uri',
                v_artifact_uri,

                'version_2_checksum',
                v_checksum,

                'version_2_published_by',
                btrim(p_published_by),

                'version_2_published_at',
                v_now,

                'revision_source_packet_id',
                v_packet.packet_id
            ),

        updated_at =
            v_now

    where cad.id =
          v_delivery.id
    returning *
    into v_delivery;

    -- --------------------------------------------------------
    -- Advance enrollment to authenticated access verification
    -- --------------------------------------------------------

    update public.program_enrollments pe
    set
        next_step_key =
            'VERIFY-REVISED-REPORT-ACCESS',

        progress_percent =
            greatest(pe.progress_percent, 70),

        metadata =
            coalesce(pe.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'starting_point_report_revision_required',
                false,

                'starting_point_report_previous_version_id',
                v_previous_version.id,

                'starting_point_report_previous_version_label',
                v_previous_version.version_label,

                'starting_point_report_previous_version_status',
                v_previous_version.version_status,

                'starting_point_report_current_version_id',
                v_new_version.id,

                'starting_point_report_current_version_label',
                v_new_version.version_label,

                'starting_point_report_artifact_uri',
                v_artifact_uri,

                'starting_point_report_delivery_status',
                v_delivery.delivery_status,

                'starting_point_report_version_2_published_by',
                btrim(p_published_by),

                'starting_point_report_version_2_published_at',
                v_now,

                'starting_point_report_access_verification_required',
                true
            ),

        updated_at =
            v_now

    where pe.id =
          v_enrollment.id
    returning *
    into v_enrollment;

    -- --------------------------------------------------------
    -- Auditable publication evidence
    -- --------------------------------------------------------

    insert into public.audit_log (
        actor,
        action,
        entity_type,
        entity_id,
        before_value,
        after_value,
        environment
    )
    values (
        btrim(p_published_by),

        'starting_point_report_version_2_published',

        'platform_artifacts',

        v_artifact.artifact_key,

        jsonb_build_object(
            'artifact_id',
            v_artifact.id,

            'version_id',
            v_previous_version.id,

            'version_label',
            '1',

            'version_status',
            'current',

            'delivery_id',
            v_delivery.id,

            'delivery_status',
            'available',

            'next_step_key',
            'REVISE-STARTING-POINT-REPORT',

            'progress_percent',
            65
        ),

        jsonb_build_object(
            'artifact_id',
            v_artifact.id,

            'previous_version_id',
            v_previous_version.id,

            'previous_version_label',
            v_previous_version.version_label,

            'previous_version_status',
            v_previous_version.version_status,

            'current_version_id',
            v_new_version.id,

            'current_version_label',
            v_new_version.version_label,

            'current_version_status',
            v_new_version.version_status,

            'artifact_uri',
            v_new_version.artifact_uri,

            'delivery_id',
            v_delivery.id,

            'delivery_status',
            v_delivery.delivery_status,

            'customer_visible',
            v_delivery.customer_visible,

            'next_step_key',
            v_enrollment.next_step_key,

            'progress_percent',
            v_enrollment.progress_percent
        ),

        v_enrollment.environment
    );

    return query
    select
        v_artifact.id,
        v_artifact.artifact_key,
        v_previous_version.id,
        v_previous_version.version_label,
        v_previous_version.version_status,
        v_new_version.id,
        v_new_version.version_label,
        v_new_version.version_status,
        v_delivery.id,
        v_delivery.delivery_key,
        v_delivery.delivery_status,
        v_delivery.customer_visible,
        v_enrollment.enrollment_key,
        v_enrollment.next_step_key,
        v_enrollment.progress_percent,
        'revised_starting_point_report_v2_published'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."publish_revised_starting_point_report_v2"("p_enrollment_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_published_by" "text", "p_publication_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_checkout_policy_acceptance"("p_enrollment_key" "text", "p_policy_version_key" "text", "p_acceptance_method" "text", "p_accepted_by" "text", "p_metadata" "jsonb" DEFAULT '{}'::"jsonb") RETURNS TABLE("result_acceptance_id" "uuid", "result_acceptance_key" "text", "result_policy_version_id" "uuid", "result_policy_version_key" "text", "result_enrollment_id" "uuid", "result_enrollment_key" "text", "result_purchase_key" "text", "result_acceptance_method" "text", "result_accepted_at" timestamp with time zone, "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_policy public.commercial_policy_versions%rowtype;
    v_acceptance public.checkout_policy_acceptances%rowtype;
    v_acceptance_key text;
begin
    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_policy_version_key is null
       or btrim(p_policy_version_key) = ''
    then
        raise exception
            'Policy version key is required.';
    end if;

    if p_acceptance_method not in (
        'hosted_checkout',
        'manual_controlled_test',
        'admin_recorded'
    ) then
        raise exception
            'Invalid checkout policy acceptance method.';
    end if;

    if p_accepted_by is null
       or btrim(p_accepted_by) = ''
    then
        raise exception
            'Accepted-by identity is required.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
        upper(btrim(p_enrollment_key))
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    select cpv.*
    into v_policy
    from public.commercial_policy_versions cpv
    where cpv.policy_version_key =
        upper(btrim(p_policy_version_key));

    if not found then
        raise exception
            'Commercial policy version does not exist.';
    end if;

    if v_policy.policy_status <> 'active'
       or v_policy.effective_at is null
       or v_policy.effective_at > now()
    then
        raise exception
            'Checkout acceptance requires a currently effective active policy.';
    end if;

    if v_policy.environment <> v_enrollment.environment then
        raise exception
            'Policy and enrollment environments must match.';
    end if;

    v_acceptance_key :=
        'CPA-' ||
        replace(v_enrollment.enrollment_key, 'ENR-', '') ||
        '-' ||
        replace(v_policy.policy_version_key, 'POL-', '');

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            v_acceptance_key,
            0
        )
    );

    select cpa.*
    into v_acceptance
    from public.checkout_policy_acceptances cpa
    where cpa.acceptance_key = v_acceptance_key;

    if found then
        if v_acceptance.policy_version_id <> v_policy.id
           or v_acceptance.enrollment_id <> v_enrollment.id
           or v_acceptance.organization_id <>
              v_enrollment.organization_id
           or v_acceptance.user_profile_id <>
              v_enrollment.user_profile_id
           or v_acceptance.purchase_key <>
              v_enrollment.purchase_key
           or v_acceptance.acceptance_method <>
              p_acceptance_method
           or coalesce(v_acceptance.accepted_by, '') <>
              btrim(p_accepted_by)
        then
            raise exception
                'Checkout policy acceptance replay conflicts with the existing acceptance.';
        end if;

        return query
        select
            v_acceptance.id,
            v_acceptance.acceptance_key,
            v_acceptance.policy_version_id,
            v_acceptance.policy_version_key_snapshot,
            v_acceptance.enrollment_id,
            v_enrollment.enrollment_key,
            v_acceptance.purchase_key,
            v_acceptance.acceptance_method,
            v_acceptance.accepted_at,
            'existing_checkout_acceptance_returned'::text,
            true;

        return;
    end if;

    insert into public.checkout_policy_acceptances (
        acceptance_key,
        policy_version_id,
        enrollment_id,
        organization_id,
        user_profile_id,
        purchase_key,
        policy_version_key_snapshot,
        policy_title_snapshot,
        acknowledgment_text_snapshot,
        acceptance_method,
        accepted_at,
        accepted_by,
        environment,
        metadata
    )
    values (
        v_acceptance_key,
        v_policy.id,
        v_enrollment.id,
        v_enrollment.organization_id,
        v_enrollment.user_profile_id,
        v_enrollment.purchase_key,
        v_policy.policy_version_key,
        v_policy.policy_title,
        v_policy.checkout_acknowledgment_text,
        p_acceptance_method,
        now(),
        btrim(p_accepted_by),
        v_enrollment.environment,
        coalesce(p_metadata, '{}'::jsonb) ||
        jsonb_build_object(
            'policy_key',
            v_policy.policy_key,
            'version_label',
            v_policy.version_label,
            'enrollment_key',
            v_enrollment.enrollment_key
        )
    )
    returning *
    into v_acceptance;

    return query
    select
        v_acceptance.id,
        v_acceptance.acceptance_key,
        v_acceptance.policy_version_id,
        v_acceptance.policy_version_key_snapshot,
        v_acceptance.enrollment_id,
        v_enrollment.enrollment_key,
        v_acceptance.purchase_key,
        v_acceptance.acceptance_method,
        v_acceptance.accepted_at,
        'checkout_policy_acceptance_recorded'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."record_checkout_policy_acceptance"("p_enrollment_key" "text", "p_policy_version_key" "text", "p_acceptance_method" "text", "p_accepted_by" "text", "p_metadata" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_controlled_full_refund"("p_enrollment_key" "text", "p_idempotency_key" "text", "p_refunded_by" "text", "p_refund_reason" "text", "p_metadata" "jsonb" DEFAULT '{}'::"jsonb") RETURNS TABLE("result_refund_payment_key" "text", "result_original_payment_key" "text", "result_enrollment_key" "text", "result_refund_amount" numeric, "result_currency_code" "text", "result_refund_status" "text", "result_enrollment_status" "text", "processing_result" "text", "idempotent_no_op" boolean, "external_call_performed" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_sale public.payment_transactions%rowtype;
    v_existing_refund public.payment_transactions%rowtype;
    v_refund public.payment_transactions%rowtype;
    v_refund_payment_key text;
    v_now timestamptz := now();
begin
    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_idempotency_key is null
       or btrim(p_idempotency_key) = ''
    then
        raise exception
            'Refund idempotency key is required.';
    end if;

    if p_refunded_by is null
       or btrim(p_refunded_by) = ''
    then
        raise exception
            'Refunded-by identity is required.';
    end if;

    if p_refund_reason is null
       or btrim(p_refund_reason) = ''
    then
        raise exception
            'Refund reason is required.';
    end if;

    if upper(btrim(p_idempotency_key)) <>
       btrim(p_idempotency_key)
    then
        raise exception
            'Refund idempotency key must be uppercase.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
        upper(btrim(p_enrollment_key))
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    /*
     * Replay is checked before current eligibility because the
     * first successful call changes the enrollment and original
     * verified sale to refunded states.
     */
    select pt.*
    into v_existing_refund
    from public.payment_transactions pt
    where pt.idempotency_key =
        upper(btrim(p_idempotency_key));

    if found then
        if v_existing_refund.transaction_type <> 'refund'
           or v_existing_refund.enrollment_id <>
              v_enrollment.id
           or v_existing_refund.purchase_key <>
              v_enrollment.purchase_key
           or v_existing_refund.organization_id <>
              v_enrollment.organization_id
           or v_existing_refund.amount <>
              v_enrollment.price_amount
           or v_existing_refund.currency_code <>
              v_enrollment.currency_code
           or v_existing_refund.transaction_status <>
              'refunded'
        then
            raise exception
                'Refund idempotency replay conflicts with the existing transaction.';
        end if;

        return query
        select
            v_existing_refund.payment_key,
            v_existing_refund.metadata ->>
                'original_payment_key',
            v_enrollment.enrollment_key,
            v_existing_refund.amount,
            v_existing_refund.currency_code,
            v_existing_refund.transaction_status,
            v_enrollment.enrollment_status,
            'existing_controlled_refund_returned'::text,
            true,
            false;

        return;
    end if;

    if v_enrollment.environment <> 'test' then
        raise exception
            'Controlled refund recording is restricted to the test environment.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.activated_at is null
    then
        raise exception
            'Only an active verified enrollment may receive this controlled full refund.';
    end if;

    select pt.*
    into v_sale
    from public.payment_transactions pt
    where pt.enrollment_id = v_enrollment.id
      and pt.transaction_type = 'sale'
      and pt.transaction_status = 'verified'
    order by pt.verified_at desc, pt.created_at desc
    limit 1
    for update;

    if not found then
        raise exception
            'No verified sale exists for the enrollment.';
    end if;

    if v_sale.amount <> v_enrollment.price_amount
       or v_sale.currency_code <>
          v_enrollment.currency_code
       or v_sale.purchase_key <>
          v_enrollment.purchase_key
       or v_sale.organization_id <>
          v_enrollment.organization_id
       or v_sale.environment <>
          v_enrollment.environment
    then
        raise exception
            'Verified sale does not match the enrollment refund contract.';
    end if;

    if exists (
        select 1
        from public.payment_transactions pt
        where pt.enrollment_id = v_enrollment.id
          and pt.transaction_type = 'refund'
    ) then
        raise exception
            'A refund transaction already exists for this enrollment.';
    end if;

    v_refund_payment_key :=
        'PAY-MVP-L12-' ||
        upper(
            replace(
                gen_random_uuid()::text,
                '-',
                ''
            )
        );

    insert into public.payment_transactions (
        payment_key,
        idempotency_key,
        enrollment_id,
        purchase_key,
        organization_id,
        processor_key,
        transaction_type,
        transaction_status,
        amount,
        currency_code,
        processor_status,
        processor_response_code,
        processor_response_message,
        refunded_at,
        processed_at,
        raw_request,
        raw_response,
        raw_callback,
        metadata,
        environment
    )
    values (
        v_refund_payment_key,
        upper(btrim(p_idempotency_key)),
        v_enrollment.id,
        v_enrollment.purchase_key,
        v_enrollment.organization_id,
        v_sale.processor_key,
        'refund',
        'refunded',
        v_sale.amount,
        v_sale.currency_code,
        'CONTROLLED_INTERNAL_TEST',
        'CONTROLLED_REFUND_RECORDED',
        'Controlled internal full-refund test; no processor request or money movement occurred.',
        v_now,
        v_now,
        jsonb_build_object(
            'refund_type', 'full',
            'original_payment_key', v_sale.payment_key,
            'original_processor_transaction_id',
                v_sale.processor_transaction_id,
            'refund_reason', btrim(p_refund_reason),
            'refunded_by', btrim(p_refunded_by),
            'test_only', true
        ),
        '{}'::jsonb,
        '{}'::jsonb,
        coalesce(p_metadata, '{}'::jsonb) ||
        jsonb_build_object(
            'controlled_test', true,
            'external_request_created', false,
            'external_call_performed', false,
            'money_movement_occurred', false,
            'original_payment_key', v_sale.payment_key,
            'original_payment_id', v_sale.id,
            'original_processor_transaction_id',
                v_sale.processor_transaction_id,
            'refund_reason', btrim(p_refund_reason),
            'refunded_by', btrim(p_refunded_by)
        ),
        v_enrollment.environment
    )
    returning *
    into v_refund;

    update public.payment_transactions pt
    set
        transaction_status = 'refunded',
        refunded_at = v_now,
        metadata = pt.metadata || jsonb_build_object(
            'controlled_refund_payment_key',
                v_refund.payment_key,
            'controlled_refund_recorded_at',
                v_now,
            'external_refund_performed',
                false
        )
    where pt.id = v_sale.id
      and pt.transaction_status = 'verified';

    if not found then
        raise exception
            'Verified sale changed before refund recording completed.';
    end if;

    update public.program_enrollments pe
    set
        enrollment_status = 'refunded',
        payment_status = 'refunded',
        refunded_at = v_now,
        metadata = pe.metadata || jsonb_build_object(
            'refund_payment_key',
                v_refund.payment_key,
            'refunded_original_payment_key',
                v_sale.payment_key,
            'controlled_refund_recorded_at',
                v_now,
            'external_refund_performed',
                false,
            'money_movement_occurred',
                false
        )
    where pe.id = v_enrollment.id
      and pe.enrollment_status = 'active'
      and pe.payment_status = 'verified';

    if not found then
        raise exception
            'Enrollment changed before refund recording completed.';
    end if;

    return query
    select
        v_refund.payment_key,
        v_sale.payment_key,
        v_enrollment.enrollment_key,
        v_refund.amount,
        v_refund.currency_code,
        v_refund.transaction_status,
        'refunded'::text,
        'controlled_full_refund_recorded'::text,
        false,
        false;
end;
$$;


ALTER FUNCTION "public"."record_controlled_full_refund"("p_enrollment_key" "text", "p_idempotency_key" "text", "p_refunded_by" "text", "p_refund_reason" "text", "p_metadata" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."record_payment_non_success"("p_idempotency_key" "text", "p_result_status" "text", "p_processor_event_id" "text", "p_processor_transaction_id" "text" DEFAULT NULL::"text", "p_processor_status" "text" DEFAULT NULL::"text", "p_processor_response_code" "text" DEFAULT NULL::"text", "p_processor_response_message" "text" DEFAULT NULL::"text", "p_raw_callback" "jsonb" DEFAULT '{}'::"jsonb") RETURNS TABLE("result_payment_key" "text", "processing_result" "text", "payment_transaction_status" "text", "enrollment_payment_status" "text", "enrollment_status_value" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
    v_payment public.payment_transactions%rowtype;
    v_enrollment public.program_enrollments%rowtype;
begin
    if p_idempotency_key is null
       or btrim(p_idempotency_key) = ''
    then
        raise exception 'Idempotency key is required.';
    end if;

    if p_result_status not in ('failed', 'cancelled') then
        raise exception
            'Non-success result must be failed or cancelled.';
    end if;

    if p_processor_event_id is null
       or btrim(p_processor_event_id) = ''
    then
        raise exception 'Processor event ID is required.';
    end if;

    select p.*
    into v_payment
    from public.payment_transactions p
    where p.idempotency_key = p_idempotency_key
    for update;

    if not found then
        raise exception
            'No payment transaction exists for the supplied idempotency key.';
    end if;

    select e.*
    into v_enrollment
    from public.program_enrollments e
    where e.id = v_payment.enrollment_id
    for update;

    if not found then
        raise exception
            'The linked enrollment does not exist.';
    end if;

    if v_payment.processor_key <> 'PAYA' then
        raise exception
            'The payment transaction is not assigned to PAYA.';
    end if;

    if v_payment.transaction_type <> 'sale' then
        raise exception
            'Only sale attempts may use this result handler.';
    end if;

    -- Idempotent replay of the same non-success result.
    if v_payment.transaction_status = p_result_status then
        if v_payment.processor_event_id
               is distinct from p_processor_event_id
           or v_payment.processor_transaction_id
               is distinct from p_processor_transaction_id
        then
            raise exception
                'Non-success replay does not match stored processor identity.';
        end if;

        return query
        select
            v_payment.payment_key,
            'already_recorded'::text,
            v_payment.transaction_status,
            v_enrollment.payment_status,
            v_enrollment.enrollment_status;

        return;
    end if;

    if v_payment.transaction_status not in ('created', 'pending') then
        raise exception
            'Payment transaction is not eligible for a non-success result.';
    end if;

    -- Prevent processor event reuse.
    if exists (
        select 1
        from public.payment_transactions p
        where p.id <> v_payment.id
          and p.processor_key = v_payment.processor_key
          and p.processor_event_id = p_processor_event_id
    ) then
        raise exception
            'Processor event ID has already been used.';
    end if;

    -- Prevent transaction identity reuse when supplied.
    if p_processor_transaction_id is not null
       and exists (
            select 1
            from public.payment_transactions p
            where p.id <> v_payment.id
              and p.processor_key = v_payment.processor_key
              and p.processor_transaction_id =
                  p_processor_transaction_id
              and p.transaction_type = 'sale'
       )
    then
        raise exception
            'Processor transaction ID has already been used for a sale.';
    end if;

    update public.payment_transactions p
    set
        transaction_status = p_result_status,
        processor_event_id = p_processor_event_id,
        processor_transaction_id =
            p_processor_transaction_id,
        processor_status = p_processor_status,
        processor_response_code =
            p_processor_response_code,
        processor_response_message =
            p_processor_response_message,

        failed_at = case
            when p_result_status = 'failed'
            then now()
            else p.failed_at
        end,

        cancelled_at = case
            when p_result_status = 'cancelled'
            then now()
            else p.cancelled_at
        end,

        processed_at = now(),
        raw_callback = coalesce(
            p_raw_callback,
            '{}'::jsonb
        )
    where p.id = v_payment.id
    returning p.*
    into v_payment;

    -- A failed attempt is visible as failed on the enrollment.
    -- A cancelled attempt remains unpaid so another attempt can begin.
    update public.program_enrollments e
    set
        payment_status = case
            when p_result_status = 'failed'
            then 'failed'
            else 'unpaid'
        end,

        metadata = e.metadata || jsonb_build_object(
            'last_payment_result',
            p_result_status,
            'last_payment_key',
            v_payment.payment_key,
            'last_payment_processed_at',
            now()
        )
    where e.id = v_enrollment.id
      and e.enrollment_status = 'pending_payment'
      and e.activated_at is null
    returning e.*
    into v_enrollment;

    if not found then
        raise exception
            'Enrollment is not eligible for non-success payment processing.';
    end if;

    return query
    select
        v_payment.payment_key,
        'recorded_non_success'::text,
        v_payment.transaction_status,
        v_enrollment.payment_status,
        v_enrollment.enrollment_status;
end;
$$;


ALTER FUNCTION "public"."record_payment_non_success"("p_idempotency_key" "text", "p_result_status" "text", "p_processor_event_id" "text", "p_processor_transaction_id" "text", "p_processor_status" "text", "p_processor_response_code" "text", "p_processor_response_message" "text", "p_raw_callback" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."register_paya_transaction_postback"() RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'vault', 'net'
    AS $$
declare
    v_config public.payment_processor_configurations%rowtype;

    v_merchant jsonb;
    v_api jsonb;
    v_webhook jsonb;

    v_developer_id text;
    v_user_id text;
    v_user_api_key text;
    v_location_id text;
    v_product_transaction_id text;

    v_basic_username text;
    v_basic_password text;

    v_request_id bigint;
begin
    select c.*
    into v_config
    from public.payment_processor_configurations c
    where upper(c.processor_key) = 'PAYA'
      and c.environment = 'test';

    if not found then
        raise exception
            'PAYA test configuration was not found.';
    end if;

    if v_config.webhook_receiver_identifier is null
       or btrim(v_config.webhook_receiver_identifier) = ''
    then
        raise exception
            'PAYA postback receiver URL is not configured.';
    end if;

    select decrypted_secret::jsonb
    into v_merchant
    from vault.decrypted_secrets
    where name =
        v_config.merchant_identifier_secret_name;

    if not found then
        raise exception
            'PAYA merchant identifier secret was not found.';
    end if;

    select decrypted_secret::jsonb
    into v_api
    from vault.decrypted_secrets
    where name =
        v_config.api_credential_secret_name;

    if not found then
        raise exception
            'PAYA API credential secret was not found.';
    end if;

    select decrypted_secret::jsonb
    into v_webhook
    from vault.decrypted_secrets
    where name =
        v_config.webhook_secret_name;

    if not found then
        raise exception
            'PAYA webhook secret was not found.';
    end if;

    v_developer_id :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_merchant,
                    'developer_id'
                )
            ),
            ''
        );

    v_user_id :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_merchant,
                    'integration_user_id'
                )
            ),
            ''
        );

    v_location_id :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_merchant,
                    'location_id'
                )
            ),
            ''
        );

    v_product_transaction_id :=
        coalesce(
            nullif(
                btrim(
                    jsonb_extract_path_text(
                        v_merchant,
                        'product_transaction_id'
                    )
                ),
                ''
            ),
            nullif(
                btrim(
                    jsonb_extract_path_text(
                        v_merchant,
                        'product_transaction_id_cc'
                    )
                ),
                ''
            )
        );

    v_user_api_key :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_api,
                    'user_api_key'
                )
            ),
            ''
        );

    v_basic_username :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_webhook,
                    'basic_auth_username'
                )
            ),
            ''
        );

    v_basic_password :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_webhook,
                    'basic_auth_password'
                )
            ),
            ''
        );

    if v_developer_id is null
       or v_user_id is null
       or v_user_api_key is null
       or v_location_id is null
       or v_product_transaction_id is null
       or v_basic_username is null
       or v_basic_password is null
    then
        raise exception
            'Required PAYA postback registration configuration is incomplete.';
    end if;

    select net.http_post(
        url :=
            'https://api.sandbox.payaconnect.com/v2/postbackconfigs',

        headers :=
            jsonb_build_object(
                'Content-Type',
                'application/json',
                'Accept',
                'application/json',
                'developer-id',
                v_developer_id,
                'user-id',
                v_user_id,
                'user-api-key',
                v_user_api_key
            ),

        body :=
            jsonb_build_object(
                'postbackconfig',
                jsonb_build_object(
                    'location_id',
                    v_location_id,

                    'resource',
                    'transaction',

                    'url',
                    v_config.webhook_receiver_identifier,

                    'product_transaction_id',
                    v_product_transaction_id,

                    'basic_auth_username',
                    v_basic_username,

                    'basic_auth_password',
                    v_basic_password,

                    'expands',
                    '',

                    'format',
                    'api-default',

                    'on_create',
                    1,

                    'on_update',
                    1,

                    'on_delete',
                    0,

                    'is_active',
                    1,

                    'number_of_attempts',
                    5,

                    'attempt_interval',
                    300
                )
            ),

        timeout_milliseconds := 10000
    )
    into v_request_id;

    return v_request_id;
end;
$$;


ALTER FUNCTION "public"."register_paya_transaction_postback"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."register_starting_point_report"("p_enrollment_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_created_by" "text", "p_notes" "text" DEFAULT NULL::"text") RETURNS TABLE("result_artifact_id" "uuid", "result_artifact_key" "text", "result_artifact_version_id" "uuid", "result_delivery_id" "uuid", "result_delivery_key" "text", "result_delivery_status" "text", "result_customer_visible" boolean, "result_enrollment_key" "text", "result_deliverable_status" "text", "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_artifact public.platform_artifacts%rowtype;
    v_version public.platform_artifact_versions%rowtype;
    v_delivery public.customer_artifact_deliveries%rowtype;

    v_artifact_key text;
    v_delivery_key text;
    v_version_label text := '1';
begin
    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_created_by is null
       or btrim(p_created_by) = ''
    then
        raise exception
            'Created-by identity is required.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key = upper(btrim(p_enrollment_key))
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
    then
        raise exception
            'Starting Point Report requires an active, payment-verified enrollment.';
    end if;

    if v_enrollment.next_step_key <> 'STARTING-POINT-REPORT' then
        raise exception
            'Enrollment is not currently awaiting the Starting Point Report.';
    end if;

    v_artifact_key :=
        'SPR-' || v_enrollment.enrollment_key;

    v_delivery_key :=
        'CAD-SPR-' || v_enrollment.enrollment_key;

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            v_artifact_key,
            0
        )
    );

    select a.*
    into v_artifact
    from public.platform_artifacts a
    where a.artifact_key = v_artifact_key;

    if found then
        select av.*
        into v_version
        from public.platform_artifact_versions av
        where av.artifact_id = v_artifact.id
          and av.is_current = true;

        if not found then
            raise exception
                'Existing Starting Point Report artifact has no current version.';
        end if;

        select cad.*
        into v_delivery
        from public.customer_artifact_deliveries cad
        where cad.delivery_key = v_delivery_key;

        if not found then
            raise exception
                'Existing Starting Point Report artifact has no delivery authorization.';
        end if;

        if v_artifact.artifact_type <> 'starting_point_report'
           or v_artifact.environment <> v_enrollment.environment
           or v_version.environment <> v_enrollment.environment
           or v_delivery.enrollment_id <> v_enrollment.id
           or v_delivery.organization_id <> v_enrollment.organization_id
           or v_delivery.artifact_id <> v_artifact.id
           or v_delivery.artifact_version_id <> v_version.id
           or v_delivery.delivery_type <> 'starting_point_report'
        then
            raise exception
                'Starting Point Report idempotency key conflicts with existing records.';
        end if;

        if coalesce(v_version.artifact_uri, '') <>
           coalesce(nullif(btrim(p_artifact_uri), ''), '')
           or coalesce(v_version.checksum, '') <>
              coalesce(nullif(btrim(p_checksum), ''), '')
        then
            raise exception
                'Starting Point Report replay conflicts with the existing version content.';
        end if;

        return query
        select
            v_artifact.id,
            v_artifact.artifact_key,
            v_version.id,
            v_delivery.id,
            v_delivery.delivery_key,
            v_delivery.delivery_status,
            v_delivery.customer_visible,
            v_enrollment.enrollment_key,
            v_enrollment.deliverable_status,
            'existing_starting_point_report_returned'::text,
            true;

        return;
    end if;

    insert into public.platform_artifacts (
        artifact_key,
        artifact_name,
        artifact_type,
        artifact_status,
        artifact_uri,
        storage_provider,
        version_label,
        checksum,
        environment
    )
    values (
        v_artifact_key,
        'Starting Point Report — ' ||
            v_enrollment.enrollment_key,
        'starting_point_report',
        'active',
        nullif(btrim(p_artifact_uri), ''),
        case
            when nullif(btrim(p_artifact_uri), '') is null
                then 'pending'
            else 'external_uri'
        end,
        v_version_label,
        nullif(btrim(p_checksum), ''),
        v_enrollment.environment
    )
    returning *
    into v_artifact;

    insert into public.platform_artifact_versions (
        artifact_id,
        version_label,
        version_status,
        is_current,
        artifact_uri,
        checksum,
        release_id,
        created_by,
        environment
    )
    values (
        v_artifact.id,
        v_version_label,
        'current',
        true,
        nullif(btrim(p_artifact_uri), ''),
        nullif(btrim(p_checksum), ''),
        null,
        btrim(p_created_by),
        v_enrollment.environment
    )
    returning *
    into v_version;

    insert into public.customer_artifact_deliveries (
        delivery_key,
        enrollment_id,
        organization_id,
        artifact_id,
        artifact_version_id,
        delivery_type,
        delivery_status,
        customer_visible,
        approved_by,
        approved_at,
        made_available_at,
        delivered_at,
        replaced_at,
        revoked_at,
        notes,
        environment,
        metadata
    )
    values (
        v_delivery_key,
        v_enrollment.id,
        v_enrollment.organization_id,
        v_artifact.id,
        v_version.id,
        'starting_point_report',
        'pending_review',
        false,
        null,
        null,
        null,
        null,
        null,
        null,
        concat_ws(
            E'\n',
            'Created by register_starting_point_report.',
            nullif(btrim(p_notes), '')
        ),
        v_enrollment.environment,
        jsonb_build_object(
            'enrollment_key',
            v_enrollment.enrollment_key,
            'intake_submission_id',
            v_enrollment.intake_submission_id,
            'created_by',
            btrim(p_created_by)
        )
    )
    returning *
    into v_delivery;

    update public.program_enrollments pe
    set
        deliverable_status = 'pending_review',
        metadata =
            coalesce(pe.metadata, '{}'::jsonb) ||
            jsonb_build_object(
                'starting_point_report_artifact_key',
                v_artifact.artifact_key,
                'starting_point_report_delivery_key',
                v_delivery.delivery_key,
                'starting_point_report_registered_at',
                now()
            ),
        updated_at = now()
    where pe.id = v_enrollment.id
    returning *
    into v_enrollment;

    return query
    select
        v_artifact.id,
        v_artifact.artifact_key,
        v_version.id,
        v_delivery.id,
        v_delivery.delivery_key,
        v_delivery.delivery_status,
        v_delivery.customer_visible,
        v_enrollment.enrollment_key,
        v_enrollment.deliverable_status,
        'starting_point_report_registered'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."register_starting_point_report"("p_enrollment_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_created_by" "text", "p_notes" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."request_paya_location_info"() RETURNS bigint
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'vault', 'net'
    AS $$
declare
    v_config public.payment_processor_configurations%rowtype;
    v_merchant jsonb;
    v_api jsonb;

    v_developer_id text;
    v_user_id text;
    v_user_api_key text;

    v_request_id bigint;
begin
    select c.*
    into v_config
    from public.payment_processor_configurations c
    where upper(c.processor_key) = 'PAYA'
      and c.environment = 'test';

    if not found then
        raise exception
            'PAYA test configuration was not found.';
    end if;

    select decrypted_secret::jsonb
    into v_merchant
    from vault.decrypted_secrets
    where name =
        v_config.merchant_identifier_secret_name;

    if not found then
        raise exception
            'PAYA merchant identifier secret was not found.';
    end if;

    select decrypted_secret::jsonb
    into v_api
    from vault.decrypted_secrets
    where name =
        v_config.api_credential_secret_name;

    if not found then
        raise exception
            'PAYA API credential secret was not found.';
    end if;

    v_developer_id :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_merchant,
                    'developer_id'
                )
            ),
            ''
        );

    v_user_id :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_merchant,
                    'integration_user_id'
                )
            ),
            ''
        );

    v_user_api_key :=
        nullif(
            btrim(
                jsonb_extract_path_text(
                    v_api,
                    'user_api_key'
                )
            ),
            ''
        );

    if v_developer_id is null
       or v_user_id is null
       or v_user_api_key is null
    then
        raise exception
            'Required PAYA API credentials are incomplete.';
    end if;

    select net.http_get(
        url :=
            'https://api.sandbox.payaconnect.com/v2/locationinfos',

        params :=
            jsonb_build_object(
                'relationship',
                'all',
                'product_transaction_active',
                '1'
            ),

        headers :=
            jsonb_build_object(
                'Accept',
                'application/json',
                'developer-id',
                v_developer_id,
                'user-id',
                v_user_id,
                'user-api-key',
                v_user_api_key
            ),

        timeout_milliseconds := 10000
    )
    into v_request_id;

    return v_request_id;
end;
$$;


ALTER FUNCTION "public"."request_paya_location_info"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."resolve_automation_action_handler"("p_action_key" "text") RETURNS TABLE("action_key" "text", "display_name" "text", "handler_type" "text", "handler_name" "text", "handler_configuration" "jsonb", "target_layer" "text", "action_is_active" boolean, "handler_is_configured" boolean)
    LANGUAGE "sql" STABLE
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$

SELECT
    a.action_key,
    a.display_name,
    a.handler_type,
    a.handler_name,
    a.handler_configuration,
    a.target_layer,
    a.is_active,

    (
        a.is_active
        AND a.handler_type IS NOT NULL
        AND a.handler_name IS NOT NULL
    ) AS handler_is_configured

FROM public.platform_automation_actions a

WHERE a.action_key = p_action_key;

$$;


ALTER FUNCTION "public"."resolve_automation_action_handler"("p_action_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."resolve_automation_execution_context"("p_work_queue_id" "text", "p_worker_name" "text") RETURNS TABLE("work_queue_id" "text", "execution_key" "text", "execution_status" "text", "execution_attempt" integer, "idempotency_key" "text", "parent_execution_key" "text", "source_table" "text", "source_record_id" "text", "source_record_label" "text", "environment" "text", "event_key" "text", "event_display_name" "text", "event_category" "text", "event_description" "text", "event_source_layer" "text", "event_is_active" boolean, "rule_key" "text", "rule_description" "text", "rule_execution_order" integer, "rule_environment" "text", "rule_is_active" boolean, "action_key" "text", "action_display_name" "text", "action_category" "text", "action_description" "text", "action_target_layer" "text", "action_is_active" boolean, "queue_status" "text", "scheduled_for" timestamp with time zone, "claimed_at" timestamp with time zone, "claimed_by" "text", "worker_name" "text", "context_is_executable" boolean)
    LANGUAGE "sql" STABLE
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
    SELECT
        q.work_queue_id,
        e.execution_key,
        e.execution_status,
        e.execution_attempt,
        e.idempotency_key,
        e.parent_execution_key,
        e.source_table,
        e.source_record_id,
        e.source_record_label,
        e.environment,

        ev.event_key,
        ev.display_name,
        ev.event_category,
        ev.description,
        ev.source_layer,
        ev.is_active,

        r.rule_key,
        r.rule_description,
        r.execution_order,
        r.environment,
        r.is_active,

        a.action_key,
        a.display_name,
        a.action_category,
        a.description,
        a.target_layer,
        a.is_active,

        q.queue_status,
        q.scheduled_for,
        q.claimed_at,
        q.claimed_by,
        q.worker_name,

        (
            q.queue_status = 'claimed'
            AND e.execution_status = 'running'
            AND q.environment = e.environment
            AND ev.is_active = true
            AND r.is_active = true
            AND a.is_active = true
            AND (
                r.environment = 'all'
                OR r.environment = e.environment
            )
        ) AS context_is_executable

    FROM public.platform_automation_work_queue q
    JOIN public.platform_automation_executions e
        ON e.execution_key = q.execution_key
    JOIN public.platform_automation_events ev
        ON ev.event_key = e.event_key
    JOIN public.platform_automation_rules r
        ON r.rule_key = e.rule_key
       AND r.event_key = e.event_key
       AND r.action_key = e.action_key
    JOIN public.platform_automation_actions a
        ON a.action_key = e.action_key
    WHERE q.work_queue_id = p_work_queue_id
      AND q.worker_name = p_worker_name
      AND q.queue_status = 'claimed'
      AND e.execution_status = 'running';
$$;


ALTER FUNCTION "public"."resolve_automation_execution_context"("p_work_queue_id" "text", "p_worker_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."resolve_automation_knowledge_context"("p_work_queue_id" "text", "p_worker_name" "text") RETURNS TABLE("work_queue_id" "text", "execution_key" "text", "action_key" "text", "knowledge_item_id" "uuid", "context_chunk_id" "uuid", "source_document_id" "uuid", "knowledge_category" "text", "knowledge_item_type" "text", "knowledge_title" "text", "chunk_title" "text", "chunk_text" "text", "context_role" "text", "resolution_reason" "text", "environment" "text", "knowledge_context_is_valid" boolean)
    LANGUAGE "sql" STABLE
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
    SELECT
        q.work_queue_id,
        e.execution_key,
        e.action_key,
        ki.id AS knowledge_item_id,
        cc.id AS context_chunk_id,
        sd.id AS source_document_id,
        ki.category AS knowledge_category,
        ki.item_type AS knowledge_item_type,
        ki.title AS knowledge_title,
        cc.chunk_title,
        cc.chunk_text,
        COALESCE(
            a.handler_configuration ->> 'knowledge_context_role',
            'governance_support'
        ) AS context_role,
        format(
            'Approved knowledge resolved for action %s using category %s and item type %s.',
            e.action_key,
            ki.category,
            ki.item_type
        ) AS resolution_reason,
        e.environment,
        (
            q.queue_status = 'claimed'
            AND e.execution_status = 'running'
            AND q.worker_name = p_worker_name
            AND q.environment = e.environment
            AND a.is_active = true
            AND COALESCE(
                (a.handler_configuration ->> 'requires_knowledge_context')::boolean,
                false
            ) = true
            AND ki.approval_status = 'Patrick Approved'
            AND ki.approved_by IS NOT NULL
            AND ki.approved_at IS NOT NULL
            AND sd.status = 'Active'
            AND cc.knowledge_item_id = ki.id
            AND (
                cc.source_document_id = sd.id
                OR cc.source_document_id IS NULL
            )
        ) AS knowledge_context_is_valid
    FROM public.platform_automation_work_queue q
    JOIN public.platform_automation_executions e
        ON e.execution_key = q.execution_key
    JOIN public.platform_automation_actions a
        ON a.action_key = e.action_key
    JOIN public.knowledge_items ki
        ON ki.category =
            a.handler_configuration ->> 'knowledge_category'
       AND ki.item_type =
            a.handler_configuration ->> 'knowledge_item_type'
    JOIN public.context_chunks cc
        ON cc.knowledge_item_id = ki.id
    JOIN public.source_documents sd
        ON sd.id = ki.source_document_id
    WHERE q.work_queue_id = p_work_queue_id
      AND q.worker_name = p_worker_name
      AND q.queue_status = 'claimed'
      AND e.execution_status = 'running'
      AND COALESCE(
            (a.handler_configuration ->> 'requires_knowledge_context')::boolean,
            false
          ) = true
      AND ki.approval_status = 'Patrick Approved'
      AND sd.status = 'Active';
$$;


ALTER FUNCTION "public"."resolve_automation_knowledge_context"("p_work_queue_id" "text", "p_worker_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
begin
  new.updated_at = now();
  return new;
end;
$$;


ALTER FUNCTION "public"."set_updated_at"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."start_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text") RETURNS TABLE("invocation_key" "text", "execution_key" "text", "work_queue_id" "text", "invocation_status" "text", "handler_type" "text", "handler_name" "text", "started_at" timestamp with time zone, "worker_name" "text")
    LANGUAGE "plpgsql"
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
BEGIN
    RETURN QUERY
    WITH eligible_invocation AS (
        SELECT
            i.invocation_key,
            i.execution_key,
            i.work_queue_id,
            i.handler_type,
            i.handler_name,
            i.worker_name
        FROM public.platform_automation_invocations i
        JOIN public.platform_automation_executions e
            ON e.execution_key = i.execution_key
        JOIN public.platform_automation_work_queue q
            ON q.work_queue_id = i.work_queue_id
           AND q.execution_key = i.execution_key
        WHERE i.invocation_key = p_invocation_key
          AND i.worker_name = p_worker_name
          AND i.invocation_status = 'prepared'
          AND i.started_at IS NULL
          AND i.completed_at IS NULL
          AND i.failed_at IS NULL
          AND NULLIF(btrim(i.handler_type), '') IS NOT NULL
          AND NULLIF(btrim(i.handler_name), '') IS NOT NULL
          AND e.execution_status = 'running'
          AND q.queue_status = 'claimed'
          AND q.worker_name = p_worker_name
          AND q.environment = i.environment
          AND e.environment = i.environment
        FOR UPDATE OF i
    ),
    started_invocation AS (
        UPDATE public.platform_automation_invocations i
        SET
            invocation_status = 'running',
            started_at = now(),
            updated_at = now()
        FROM eligible_invocation eligible
        WHERE i.invocation_key = eligible.invocation_key
        RETURNING
            i.invocation_key,
            i.execution_key,
            i.work_queue_id,
            i.invocation_status,
            i.handler_type,
            i.handler_name,
            i.started_at,
            i.worker_name
    )
    SELECT
        s.invocation_key,
        s.execution_key,
        s.work_queue_id,
        s.invocation_status,
        s.handler_type,
        s.handler_name,
        s.started_at,
        s.worker_name
    FROM started_invocation s;
END;
$$;


ALTER FUNCTION "public"."start_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."start_first_30_day_guided_action"("p_enrollment_key" "text", "p_started_by" "text", "p_due_at" timestamp with time zone DEFAULT NULL::timestamp with time zone) RETURNS TABLE("result_enrollment_key" "text", "result_action_id" "text", "result_action_status" "text", "result_current_step_key" "text", "result_next_step_key" "text", "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_action public.action_queue%rowtype;

    v_action_id text;
    v_now timestamptz := now();
begin
    -- --------------------------------------------------------
    -- Required inputs
    -- --------------------------------------------------------

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_started_by is null
       or btrim(p_started_by) = ''
    then
        raise exception
            'Started-by identity is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve and lock the existing enrollment authority
    -- --------------------------------------------------------

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
        upper(btrim(p_enrollment_key))
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    if v_enrollment.program_key <>
       'INVISIBLE-LADDER-30-DAY-AI-READY'
    then
        raise exception
            'Enrollment is not for the supported 30-Day launch program.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.activated_at is null
    then
        raise exception
            'The 30-Day Path requires an active, payment-verified enrollment.';
    end if;

    if v_enrollment.intake_status <> 'approved' then
        raise exception
            'The 30-Day Path requires an approved intake.';
    end if;

    if v_enrollment.deliverable_status <> 'ready' then
        raise exception
            'The Starting Point Report must be ready before the 30-Day Path begins.';
    end if;

    if v_enrollment.next_step_key <>
       '30-DAY-PATH'
       and v_enrollment.current_step_key <>
           '30-DAY-PATH'
    then
        raise exception
            'Enrollment is not currently eligible to begin the 30-Day Path.';
    end if;

    -- --------------------------------------------------------
    -- Require the existing authorized published deliverable
    -- --------------------------------------------------------

    if not exists (
        select 1
        from public.customer_artifact_deliveries cad
        where cad.enrollment_id = v_enrollment.id
          and cad.organization_id =
              v_enrollment.organization_id
          and cad.delivery_type =
              'starting_point_report'
          and cad.delivery_status in (
              'available',
              'delivered'
          )
          and cad.customer_visible = true
          and cad.made_available_at is not null
          and cad.revoked_at is null
          and cad.environment =
              v_enrollment.environment
    ) then
        raise exception
            'An available customer-visible Starting Point Report is required.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic first-action identity
    -- --------------------------------------------------------

    v_action_id :=
        'AQ-IL-30D-CORE-PROFILE-' ||
        v_enrollment.enrollment_key;

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            v_action_id,
            0
        )
    );

    -- --------------------------------------------------------
    -- Idempotent replay
    -- --------------------------------------------------------

    select aq.*
    into v_action
    from public.action_queue aq
    where aq.action_id = v_action_id;

    if found then
        if v_action.organization_id is distinct from
           v_enrollment.organization_id
           or coalesce(v_action.submission_id, '') <>
              coalesce(
                  v_enrollment.intake_submission_id,
                  ''
              )
           or v_action.environment is distinct from
              v_enrollment.environment
           or coalesce(
                  v_action.metadata ->> 'enrollment_key',
                  ''
              ) <>
              v_enrollment.enrollment_key
        then
            raise exception
                'The deterministic 30-Day action conflicts with an existing record.';
        end if;

        return query
        select
            v_enrollment.enrollment_key,
            v_action.action_id,
            v_action.status,
            v_enrollment.current_step_key,
            v_enrollment.next_step_key,
            'existing_first_30_day_action_returned'::text,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- Create one action using the existing action queue
    -- --------------------------------------------------------

    insert into public.action_queue (
        action_id,
        submission_id,
        organization_id,
        action_type,
        title,
        description,
        priority,
        status,
        assigned_to,
        due_at,
        source,
        metadata,
        environment
    )
    values (
        v_action_id,
        v_enrollment.intake_submission_id,
        v_enrollment.organization_id,
        'customer_guided_action',
        'Confirm or Correct Your Core Business Profile',
        concat_ws(
            E'\n',
            'Review your Starting Point Report.',
            'Confirm each core business profile field or submit the corrections needed.',
            'Your confirmation or corrections will become the first evidence item in the 30-Day Invisible Ladder path.'
        ),
        'Normal',
        'Open',
        'customer',
        p_due_at,
        'GH-IL-LAUNCH-006',
        jsonb_build_object(
            'enrollment_id',
            v_enrollment.id,
            'enrollment_key',
            v_enrollment.enrollment_key,
            'organization_id',
            v_enrollment.organization_id,
            'intake_submission_id',
            v_enrollment.intake_submission_id,
            'program_key',
            v_enrollment.program_key,
            'guided_action_key',
            'CONFIRM-CORE-BUSINESS-PROFILE',
            'expected_evidence_type',
            'core_business_profile_confirmation_or_correction',
            'created_by',
            btrim(p_started_by),
            'created_at',
            v_now
        ),
        v_enrollment.environment
    )
    returning *
    into v_action;

    -- --------------------------------------------------------
    -- Advance only the existing enrollment state
    -- --------------------------------------------------------

    update public.program_enrollments pe
    set
        current_step_key = '30-DAY-PATH',
        next_step_key =
            'CONFIRM-CORE-BUSINESS-PROFILE',

        progress_percent =
            greatest(pe.progress_percent, 35),

        metadata =
            coalesce(pe.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'first_30_day_action_id',
                v_action.action_id,
                'first_30_day_action_key',
                'CONFIRM-CORE-BUSINESS-PROFILE',
                'first_30_day_action_started_by',
                btrim(p_started_by),
                'first_30_day_action_started_at',
                v_now
            ),

        updated_at = v_now

    where pe.id = v_enrollment.id
    returning *
    into v_enrollment;

    return query
    select
        v_enrollment.enrollment_key,
        v_action.action_id,
        v_action.status,
        v_enrollment.current_step_key,
        v_enrollment.next_step_key,
        'first_30_day_action_created'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."start_first_30_day_guided_action"("p_enrollment_key" "text", "p_started_by" "text", "p_due_at" timestamp with time zone) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."start_first_tub_d_collection_action"("p_enrollment_key" "text", "p_started_by" "text", "p_due_at" timestamp with time zone DEFAULT NULL::timestamp with time zone) RETURNS TABLE("result_enrollment_key" "text", "result_action_id" "text", "result_action_status" "text", "result_current_step_key" "text", "result_next_step_key" "text", "result_progress_percent" numeric, "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_packet public.tub_entry_packets%rowtype;
    v_action public.action_queue%rowtype;

    v_action_id text;
    v_now timestamptz := now();
begin
    -- --------------------------------------------------------
    -- Required inputs
    -- --------------------------------------------------------

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_started_by is null
       or btrim(p_started_by) = ''
    then
        raise exception
            'Started-by identity is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve and lock enrollment
    -- --------------------------------------------------------

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
          upper(btrim(p_enrollment_key))
    for update;

    if not found then
        raise exception
            'Enrollment does not exist.';
    end if;

    if v_enrollment.program_key <>
       'INVISIBLE-LADDER-30-DAY-AI-READY'
    then
        raise exception
            'Enrollment is not for the supported 30-Day program.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.activated_at is null
       or v_enrollment.intake_status <> 'approved'
       or v_enrollment.deliverable_status <> 'ready'
    then
        raise exception
            'Enrollment is not eligible for TUB-D collection.';
    end if;

    -- --------------------------------------------------------
    -- Require completed first guided-action disposition
    -- --------------------------------------------------------

    if coalesce(
           v_enrollment.metadata
               ->> 'first_guided_action_disposition',
           ''
       ) <> 'accepted_no_report_change'
       or coalesce(
              v_enrollment.metadata
                  ->> 'first_guided_action_review_status',
              ''
          ) <> 'completed'
       or coalesce(
              v_enrollment.metadata
                  ->> 'first_guided_action_review_decision',
              ''
          ) <> 'approved'
    then
        raise exception
            'The first guided action is not validly completed.';
    end if;

    -- --------------------------------------------------------
    -- Resolve deterministic TUB-D packet
    -- --------------------------------------------------------

    select tep.*
    into v_packet
    from public.tub_entry_packets tep
    where tep.packet_id =
          'TUBPKT-D-' || v_enrollment.enrollment_key
    for update;

    if not found then
        raise exception
            'The deterministic TUB-D packet does not exist.';
    end if;

    if v_packet.packet_status <>
       'draft_pending_review'
       or v_packet.primary_collection_path <>
          'TUB-D / Source and Evidence Organization'
       or v_packet.readiness_outcome <>
          'selected_for_source_evidence_collection'
       or v_packet.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'The TUB-D packet is not valid for customer collection.';
    end if;

    -- --------------------------------------------------------
    -- Require correct submission and organization lineage
    -- --------------------------------------------------------

    if not exists (
        select 1
        from public.intake_submissions i
        where i.submission_id =
              v_packet.submission_id
          and i.organization_id =
              v_enrollment.organization_id
          and i.environment is not distinct from
              v_enrollment.environment
          and i.raw_payload ->> 'enrollment_key' =
              v_enrollment.enrollment_key
          and i.raw_payload ->> 'launch_gate' =
              'GH-IL-LAUNCH-007'
          and i.raw_payload ->> 'response_type' =
              'confirm'
          and i.raw_payload ->> 'evidence_state' =
              'no_evidence_yet'
          and i.raw_payload ->> 'provenance' =
              'authenticated_customer_submission'
    ) then
        raise exception
            'The TUB-D packet submission lineage is invalid.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic action identity and lock
    -- --------------------------------------------------------

    v_action_id :=
        'AQ-IL-30D-TUB-D-SOURCES-' ||
        v_enrollment.enrollment_key;

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            v_action_id,
            0
        )
    );

    -- --------------------------------------------------------
    -- Idempotent replay must precede new-action gate
    -- --------------------------------------------------------

    select aq.*
    into v_action
    from public.action_queue aq
    where aq.action_id = v_action_id;

    if found then
        if v_action.organization_id is distinct from
           v_enrollment.organization_id
           or v_action.submission_id is distinct from
              v_packet.submission_id
           or v_action.environment is distinct from
              v_enrollment.environment
           or v_action.action_type <>
              'customer_guided_action'
           or v_action.source <>
              'GH-IL-LAUNCH-008'
           or coalesce(
                  v_action.metadata ->> 'enrollment_key',
                  ''
              ) <> v_enrollment.enrollment_key
           or coalesce(
                  v_action.metadata ->> 'tub_packet_id',
                  ''
              ) <> v_packet.packet_id
           or coalesce(
                  v_action.metadata ->> 'guided_action_key',
                  ''
              ) <> 'COLLECT-TUB-D-SOURCES'
           or coalesce(
                  v_action.metadata
                      ->> 'expected_evidence_type',
                  ''
              ) <> 'source_and_evidence_inventory'
        then
            raise exception
                'The deterministic TUB-D action conflicts with an existing record.';
        end if;

        if v_action.status not in (
            'Open',
            'Submitted',
            'Under Review',
            'Clarification Requested',
            'Accepted',
            'Returned',
            'Completed'
        ) then
            raise exception
                'Existing TUB-D action has an unsupported status.';
        end if;

        if v_enrollment.current_step_key <>
           '30-DAY-PATH'
           or v_enrollment.next_step_key <>
              'COLLECT-TUB-D-SOURCES'
           or v_enrollment.progress_percent < 50.00
           or coalesce(
                  v_enrollment.metadata
                      ->> 'current_guided_action_id',
                  ''
              ) <> v_action.action_id
           or coalesce(
                  v_enrollment.metadata
                      ->> 'current_guided_action_key',
                  ''
              ) <> 'COLLECT-TUB-D-SOURCES'
           or coalesce(
                  v_enrollment.metadata
                      ->> 'selected_tub_packet_id',
                  ''
              ) <> v_packet.packet_id
        then
            raise exception
                'Existing TUB-D action and enrollment state are inconsistent.';
        end if;

        return query
        select
            v_enrollment.enrollment_key,
            v_action.action_id,
            v_action.status,
            v_enrollment.current_step_key,
            v_enrollment.next_step_key,
            v_enrollment.progress_percent,
            'existing_tub_d_collection_action_returned'::text,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- New-action prerequisites apply only when action absent
    -- --------------------------------------------------------

    if v_enrollment.current_step_key <> '30-DAY-PATH'
       or v_enrollment.next_step_key <>
          'SELECT-FIRST-TUB'
       or v_enrollment.progress_percent <> 45.00
    then
        raise exception
            'Enrollment is not at the first-TUB selection gate.';
    end if;

    -- --------------------------------------------------------
    -- Create customer-visible TUB-D collection action
    -- --------------------------------------------------------

    insert into public.action_queue (
        action_id,
        submission_id,
        organization_id,
        action_type,
        title,
        description,
        priority,
        status,
        assigned_to,
        due_at,
        source,
        metadata,
        environment
    )
    values (
        v_action_id,
        v_packet.submission_id,
        v_enrollment.organization_id,
        'customer_guided_action',

        'Build Your Source and Evidence Inventory',

        concat_ws(
            E'\n',
            'Identify the documents, systems, records, accounts, files, and people that support your approved business profile.',
            'For each source, record its type, owner, location, access state, date, confidence, review status, contradictions, and approved uses.',
            'Clearly identify missing or unavailable sources.',
            'Do not include passwords, API keys, tokens, credentials, or confidential access codes.'
        ),

        'Normal',
        'Open',
        'customer',
        p_due_at,
        'GH-IL-LAUNCH-008',

        jsonb_build_object(
            'enrollment_id',
            v_enrollment.id,

            'enrollment_key',
            v_enrollment.enrollment_key,

            'organization_id',
            v_enrollment.organization_id,

            'program_key',
            v_enrollment.program_key,

            'guided_action_key',
            'COLLECT-TUB-D-SOURCES',

            'expected_evidence_type',
            'source_and_evidence_inventory',

            'tub_template_key',
            'TUB-D-SOURCE-EVIDENCE-ORGANIZATION',

            'tub_template_version',
            'v0.1',

            'tub_packet_id',
            v_packet.packet_id,

            'triggering_submission_id',
            v_packet.submission_id,

            'selection_rationale',
            'Core business profile was approved without report change, but the customer supplied no supporting evidence.',

            'completion_target',
            'Reviewed and versioned Source and Evidence Inventory.',

            'created_by',
            btrim(p_started_by),

            'created_at',
            v_now
        ),

        v_enrollment.environment
    )
    returning *
    into v_action;

    -- --------------------------------------------------------
    -- Advance existing enrollment
    -- --------------------------------------------------------

    update public.program_enrollments pe
    set
        current_step_key =
            '30-DAY-PATH',

        next_step_key =
            'COLLECT-TUB-D-SOURCES',

        progress_percent =
            greatest(pe.progress_percent, 50),

        metadata =
            coalesce(pe.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'selected_tub_key',
                'TUB-D-SOURCE-EVIDENCE-ORGANIZATION',

                'selected_tub_version',
                'v0.1',

                'selected_tub_packet_id',
                v_packet.packet_id,

                'selected_tub_action_id',
                v_action.action_id,

                'current_guided_action_id',
                v_action.action_id,

                'current_guided_action_key',
                'COLLECT-TUB-D-SOURCES',

                'tub_d_selected_by',
                btrim(p_started_by),

                'tub_d_selected_at',
                v_now
            ),

        updated_at =
            v_now

    where pe.id = v_enrollment.id
    returning *
    into v_enrollment;

    return query
    select
        v_enrollment.enrollment_key,
        v_action.action_id,
        v_action.status,
        v_enrollment.current_step_key,
        v_enrollment.next_step_key,
        v_enrollment.progress_percent,
        'tub_d_collection_action_created'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."start_first_tub_d_collection_action"("p_enrollment_key" "text", "p_started_by" "text", "p_due_at" timestamp with time zone) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."submit_first_guided_action_response"("p_enrollment_key" "text", "p_action_id" "text", "p_response_type" "text", "p_customer_statement" "text", "p_evidence_state" "text", "p_evidence_source_type" "text" DEFAULT NULL::"text", "p_evidence_reference" "text" DEFAULT NULL::"text", "p_customer_note" "text" DEFAULT NULL::"text", "p_confidence" "text" DEFAULT NULL::"text") RETURNS TABLE("result_enrollment_key" "text", "result_action_id" "text", "result_response_submission_id" "text", "result_review_id" "text", "result_action_status" "text", "result_review_status" "text", "result_next_step_key" "text", "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'auth'
    AS $$
declare
    v_profile_id uuid;
    v_enrollment public.program_enrollments%rowtype;
    v_action public.action_queue%rowtype;
    v_original_intake public.intake_submissions%rowtype;
    v_existing_submission public.intake_submissions%rowtype;
    v_existing_review public.review_queue%rowtype;
    v_delivery public.customer_artifact_deliveries%rowtype;

    v_response_type text;
    v_evidence_state text;
    v_statement text;
    v_evidence_source_type text;
    v_evidence_reference text;
    v_customer_note text;
    v_confidence text;

    v_submission_id text;
    v_review_id text;
    v_now timestamptz := now();
begin
    -- --------------------------------------------------------
    -- Authentication and input normalization
    -- --------------------------------------------------------

    if auth.uid() is null then
        raise exception
            'Authenticated user is required.';
    end if;

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_action_id is null
       or btrim(p_action_id) = ''
    then
        raise exception
            'Guided action ID is required.';
    end if;

    v_response_type :=
        lower(nullif(btrim(p_response_type), ''));

    if v_response_type not in (
        'confirm',
        'correction'
    ) then
        raise exception
            'Response type must be confirm or correction.';
    end if;

    v_statement :=
        nullif(btrim(p_customer_statement), '');

    if v_statement is null then
        raise exception
            'Customer statement is required.';
    end if;

    v_evidence_state :=
        lower(nullif(btrim(p_evidence_state), ''));

    if v_evidence_state not in (
        'provided',
        'no_evidence_yet'
    ) then
        raise exception
            'Evidence state must be provided or no_evidence_yet.';
    end if;

    v_evidence_source_type :=
        nullif(btrim(p_evidence_source_type), '');

    v_evidence_reference :=
        nullif(btrim(p_evidence_reference), '');

    v_customer_note :=
        nullif(btrim(p_customer_note), '');

    v_confidence :=
        nullif(btrim(p_confidence), '');

    if v_evidence_state = 'provided'
       and (
            v_evidence_source_type is null
         or v_evidence_reference is null
       )
    then
        raise exception
            'Provided evidence requires a source type and reference.';
    end if;

    if v_evidence_state = 'no_evidence_yet'
       and (
            v_evidence_source_type is not null
         or v_evidence_reference is not null
       )
    then
        raise exception
            'No-evidence-yet submissions must not include an evidence source or reference.';
    end if;

    -- --------------------------------------------------------
    -- Resolve authenticated customer and owned enrollment
    -- --------------------------------------------------------

    v_profile_id :=
        public.current_platform_user_profile_id();

    if v_profile_id is null then
        raise exception
            'An active platform user profile is required.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
          upper(btrim(p_enrollment_key))
      and pe.user_profile_id = v_profile_id
    for update;

    if not found then
        raise exception
            'Enrollment does not exist or is not owned by the authenticated user.';
    end if;

    if not public.current_user_is_active_organization_member(
        v_enrollment.organization_id
    ) then
        raise exception
            'Active organization membership is required.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.activated_at is null
    then
        raise exception
            'The enrollment is not active and eligible.';
    end if;

    -- --------------------------------------------------------
    -- Resolve the authoritative guided action
    --
    -- Submitted is valid here because replay occurs after the
    -- first successful customer submission.
    -- --------------------------------------------------------

    select aq.*
    into v_action
    from public.action_queue aq
    where aq.action_id =
          upper(btrim(p_action_id))
      and aq.organization_id =
          v_enrollment.organization_id
      and aq.submission_id is not distinct from
          v_enrollment.intake_submission_id
      and aq.environment is not distinct from
          v_enrollment.environment
      and aq.action_type =
          'customer_guided_action'
      and aq.source =
          'GH-IL-LAUNCH-006'
      and aq.metadata ->> 'enrollment_key' =
          v_enrollment.enrollment_key
    for update;

    if not found then
        raise exception
            'The guided action does not exist or is not authorized for this enrollment.';
    end if;

    if v_action.action_id <>
       coalesce(
           v_enrollment.metadata
               ->> 'first_30_day_action_id',
           ''
       )
    then
        raise exception
            'Guided action does not match the enrollment action authority.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic identities and serialization
    -- --------------------------------------------------------

    v_submission_id :=
        'SUB-IL-30D-RESPONSE-' ||
        v_enrollment.enrollment_key;

    v_review_id :=
        'RQ-IL-30D-RESPONSE-' ||
        v_enrollment.enrollment_key;

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            v_submission_id,
            0
        )
    );

    -- --------------------------------------------------------
    -- Idempotent replay check
    --
    -- This must occur before checking the enrollment's original
    -- pre-submission next step.
    -- --------------------------------------------------------

    select i.*
    into v_existing_submission
    from public.intake_submissions i
    where i.submission_id = v_submission_id;

    if found then
        if v_existing_submission.organization_id is distinct from
           v_enrollment.organization_id
           or v_existing_submission.contact_id is distinct from
              v_enrollment.primary_contact_id
           or v_existing_submission.environment is distinct from
              v_enrollment.environment
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'enrollment_key',
                  ''
              ) <> v_enrollment.enrollment_key
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'action_id',
                  ''
              ) <> v_action.action_id
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'response_type',
                  ''
              ) <> v_response_type
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'customer_statement',
                  ''
              ) <> v_statement
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'evidence_state',
                  ''
              ) <> v_evidence_state
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'evidence_source_type',
                  ''
              ) <> coalesce(v_evidence_source_type, '')
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'evidence_reference',
                  ''
              ) <> coalesce(v_evidence_reference, '')
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'customer_note',
                  ''
              ) <> coalesce(v_customer_note, '')
           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'confidence',
                  ''
              ) <> coalesce(v_confidence, '')
        then
            raise exception
                'Guided-action response replay conflicts with the existing submission.';
        end if;

        select rq.*
        into v_existing_review
        from public.review_queue rq
        where rq.review_id = v_review_id
          and rq.submission_id = v_submission_id;

        if not found then
            raise exception
                'Existing guided-action response has no linked review record.';
        end if;

        if v_action.status <> 'Submitted'
           or v_enrollment.current_step_key <> '30-DAY-PATH'
           or v_enrollment.next_step_key <> 'GUIDED-ACTION-REVIEW'
        then
            raise exception
                'Existing guided-action response state is inconsistent.';
        end if;

        return query
        select
            v_enrollment.enrollment_key,
            v_action.action_id,
            v_existing_submission.submission_id,
            v_existing_review.review_id,
            v_action.status,
            v_existing_review.status,
            v_enrollment.next_step_key,
            'existing_guided_action_response_returned'::text,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- New-submission eligibility only
    -- --------------------------------------------------------

    if v_enrollment.current_step_key <> '30-DAY-PATH'
       or v_enrollment.next_step_key <>
          'CONFIRM-CORE-BUSINESS-PROFILE'
    then
        raise exception
            'The enrollment is not awaiting the first guided-action response.';
    end if;

    if v_action.status <> 'Open' then
        raise exception
            'Only an open guided action may receive its first customer submission.';
    end if;

    -- --------------------------------------------------------
    -- Require the unchanged approved published report
    -- --------------------------------------------------------

    select cad.*
    into v_delivery
    from public.customer_artifact_deliveries cad
    where cad.enrollment_id = v_enrollment.id
      and cad.organization_id =
          v_enrollment.organization_id
      and cad.delivery_type =
          'starting_point_report'
      and cad.delivery_status in (
          'available',
          'delivered'
      )
      and cad.customer_visible = true
      and cad.made_available_at is not null
      and cad.revoked_at is null
      and cad.environment =
          v_enrollment.environment
    order by cad.made_available_at desc
    limit 1;

    if not found then
        raise exception
            'A current customer-visible Starting Point Report is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve the original intake
    -- --------------------------------------------------------

    select i.*
    into v_original_intake
    from public.intake_submissions i
    where i.submission_id =
          v_enrollment.intake_submission_id;

    if not found then
        raise exception
            'The enrollment intake submission does not exist.';
    end if;

    if v_original_intake.organization_id is distinct from
       v_enrollment.organization_id
       or v_original_intake.contact_id is distinct from
          v_enrollment.primary_contact_id
    then
        raise exception
            'The original intake tenant linkage is inconsistent.';
    end if;

    -- --------------------------------------------------------
    -- Create governed customer response
    -- --------------------------------------------------------

    insert into public.intake_submissions (
        submission_id,
        submitted_at,
        form_version,
        organization_id,
        contact_id,
        business_name,
        contact_name,
        email,
        phone,
        location_or_service_area,
        business_stage,
        path_self_select,
        industry,
        team_size,
        operating_model,
        primary_concern,
        urgency,
        public_presence_status,
        digital_ai_status,
        professional_support_flags,
        sharing_level,
        ai_use_permission,
        message,
        consent_acknowledged,
        routing_status,
        notes,
        raw_payload,
        environment
    )
    values (
        v_submission_id,
        v_now,
        'GH-IL-LAUNCH-007-v0.1',
        v_enrollment.organization_id,
        v_enrollment.primary_contact_id,
        v_original_intake.business_name,
        v_original_intake.contact_name,
        v_original_intake.email,
        v_original_intake.phone,
        v_original_intake.location_or_service_area,
        v_original_intake.business_stage,
        'Invisible Ladder 30-Day Guided Action',
        v_original_intake.industry,
        v_original_intake.team_size,
        v_original_intake.operating_model,
        v_original_intake.primary_concern,
        v_original_intake.urgency,
        v_original_intake.public_presence_status,
        v_original_intake.digital_ai_status,
        v_original_intake.professional_support_flags,
        v_original_intake.sharing_level,
        v_original_intake.ai_use_permission,
        v_statement,
        true,
        'Under Review',
        'Created by submit_first_guided_action_response.',
        jsonb_build_object(
            'source',
            'guided_action_response',
            'launch_gate',
            'GH-IL-LAUNCH-007',
            'enrollment_id',
            v_enrollment.id,
            'enrollment_key',
            v_enrollment.enrollment_key,
            'organization_id',
            v_enrollment.organization_id,
            'user_profile_id',
            v_profile_id,
            'auth_user_id',
            auth.uid(),
            'action_id',
            v_action.action_id,
            'guided_action_key',
            v_action.metadata ->> 'guided_action_key',
            'response_type',
            v_response_type,
            'customer_statement',
            v_statement,
            'evidence_state',
            v_evidence_state,
            'evidence_source_type',
            v_evidence_source_type,
            'evidence_reference',
            v_evidence_reference,
            'customer_note',
            v_customer_note,
            'confidence',
            v_confidence,
            'submitted_at',
            v_now,
            'provenance',
            'authenticated_customer_submission',
            'starting_point_report_delivery_id',
            v_delivery.id,
            'starting_point_report_artifact_id',
            v_delivery.artifact_id,
            'starting_point_report_artifact_version_id',
            v_delivery.artifact_version_id
        ),
        v_enrollment.environment
    )
    returning *
    into v_existing_submission;

    -- --------------------------------------------------------
    -- Existing review route
    -- --------------------------------------------------------

    insert into public.review_queue (
        review_id,
        submission_id,
        packet_id,
        review_type,
        priority,
        reason,
        owner_or_reviewer,
        status,
        due_date,
        decision,
        decision_date,
        notes,
        environment
    )
    values (
        v_review_id,
        v_submission_id,
        null,
        '30-Day Guided Action Response Review',
        'Normal',
        'Authenticated customer confirmation or correction requires human review before the next approved step.',
        null,
        'pending',
        current_date + 7,
        null,
        null,
        format(
            'Review customer response %s for action %s and enrollment %s. The approved Starting Point Report must remain unchanged unless a separately approved revision is required.',
            v_submission_id,
            v_action.action_id,
            v_enrollment.enrollment_key
        ),
        v_enrollment.environment
    )
    returning *
    into v_existing_review;

    update public.action_queue aq
    set
        status = 'Submitted',
        metadata =
            coalesce(aq.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'response_submission_id',
                v_submission_id,
                'response_review_id',
                v_review_id,
                'response_type',
                v_response_type,
                'response_submitted_at',
                v_now
            ),
        updated_at = v_now
    where aq.id = v_action.id
    returning *
    into v_action;

    update public.program_enrollments pe
    set
        next_step_key = 'GUIDED-ACTION-REVIEW',
        progress_percent =
            greatest(pe.progress_percent, 40),
        metadata =
            coalesce(pe.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'first_guided_action_response_submission_id',
                v_submission_id,
                'first_guided_action_response_review_id',
                v_review_id,
                'first_guided_action_response_type',
                v_response_type,
                'first_guided_action_response_submitted_at',
                v_now
            ),
        updated_at = v_now
    where pe.id = v_enrollment.id
    returning *
    into v_enrollment;

    insert into public.audit_log (
        actor,
        action,
        entity_type,
        entity_id,
        before_value,
        after_value,
        environment
    )
    values (
        auth.uid()::text,
        'guided_action_response_submitted',
        'action_queue',
        v_action.action_id,
        jsonb_build_object(
            'status',
            'Open',
            'next_step_key',
            'CONFIRM-CORE-BUSINESS-PROFILE'
        ),
        jsonb_build_object(
            'status',
            v_action.status,
            'response_submission_id',
            v_submission_id,
            'review_id',
            v_review_id,
            'response_type',
            v_response_type,
            'evidence_state',
            v_evidence_state,
            'next_step_key',
            v_enrollment.next_step_key
        ),
        v_enrollment.environment
    );

    return query
    select
        v_enrollment.enrollment_key,
        v_action.action_id,
        v_existing_submission.submission_id,
        v_existing_review.review_id,
        v_action.status,
        v_existing_review.status,
        v_enrollment.next_step_key,
        'guided_action_response_submitted'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."submit_first_guided_action_response"("p_enrollment_key" "text", "p_action_id" "text", "p_response_type" "text", "p_customer_statement" "text", "p_evidence_state" "text", "p_evidence_source_type" "text", "p_evidence_reference" "text", "p_customer_note" "text", "p_confidence" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."submit_first_tub_d_source_inventory"("p_enrollment_key" "text", "p_action_id" "text", "p_source_inventory" "jsonb", "p_missing_sources" "text" DEFAULT NULL::"text", "p_customer_note" "text" DEFAULT NULL::"text", "p_confidence" "text" DEFAULT NULL::"text") RETURNS TABLE("result_enrollment_key" "text", "result_action_id" "text", "result_tub_packet_id" "text", "result_inventory_submission_id" "text", "result_review_id" "text", "result_action_status" "text", "result_review_status" "text", "result_next_step_key" "text", "processing_result" "text", "idempotent_no_op" boolean)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'auth'
    AS $$
declare
    v_profile_id uuid;

    v_enrollment public.program_enrollments%rowtype;
    v_action public.action_queue%rowtype;
    v_packet public.tub_entry_packets%rowtype;
    v_original_intake public.intake_submissions%rowtype;

    v_existing_submission public.intake_submissions%rowtype;
    v_existing_review public.review_queue%rowtype;

    v_source_inventory jsonb;
    v_missing_sources text;
    v_customer_note text;
    v_confidence text;

    v_submission_id text;
    v_review_id text;
    v_now timestamptz := now();

    v_source_count integer;
begin
    -- --------------------------------------------------------
    -- Authentication and required inputs
    -- --------------------------------------------------------

    if auth.uid() is null then
        raise exception
            'Authenticated user is required.';
    end if;

    if p_enrollment_key is null
       or btrim(p_enrollment_key) = ''
    then
        raise exception
            'Enrollment key is required.';
    end if;

    if p_action_id is null
       or btrim(p_action_id) = ''
    then
        raise exception
            'TUB-D action ID is required.';
    end if;

    if p_source_inventory is null
       or jsonb_typeof(p_source_inventory) <> 'array'
    then
        raise exception
            'Source inventory must be a JSON array.';
    end if;

    v_source_inventory := p_source_inventory;
    v_source_count := jsonb_array_length(v_source_inventory);

    if v_source_count < 1 then
        raise exception
            'Source inventory must contain at least one source.';
    end if;

    if exists (
        select 1
        from jsonb_array_elements(v_source_inventory) x(item)
        where jsonb_typeof(x.item) <> 'object'
           or nullif(
                  btrim(x.item ->> 'source_name'),
                  ''
              ) is null
    ) then
        raise exception
            'Every inventory item must be an object with source_name.';
    end if;

    v_missing_sources :=
        nullif(btrim(p_missing_sources), '');

    v_customer_note :=
        nullif(btrim(p_customer_note), '');

    v_confidence :=
        lower(nullif(btrim(p_confidence), ''));

    if v_confidence is not null
       and v_confidence not in (
           'confirmed',
           'likely',
           'uncertain',
           'unknown'
       )
    then
        raise exception
            'Confidence must be confirmed, likely, uncertain, unknown, or null.';
    end if;

    -- --------------------------------------------------------
    -- Resolve authenticated customer profile
    -- --------------------------------------------------------

    v_profile_id :=
        public.current_platform_user_profile_id();

    if v_profile_id is null then
        raise exception
            'An active platform user profile is required.';
    end if;

    -- --------------------------------------------------------
    -- Resolve and lock owned enrollment
    -- --------------------------------------------------------

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.enrollment_key =
          upper(btrim(p_enrollment_key))
      and pe.user_profile_id =
          v_profile_id
    for update;

    if not found then
        raise exception
            'Enrollment does not exist or is not owned by the authenticated user.';
    end if;

    if not public.current_user_is_active_organization_member(
        v_enrollment.organization_id
    ) then
        raise exception
            'Active organization membership is required.';
    end if;

    if v_enrollment.program_key <>
       'INVISIBLE-LADDER-30-DAY-AI-READY'
       or v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
       or v_enrollment.activated_at is null
       or v_enrollment.intake_status <> 'approved'
       or v_enrollment.deliverable_status <> 'ready'
    then
        raise exception
            'Enrollment is not active and eligible for TUB-D submission.';
    end if;

    -- --------------------------------------------------------
    -- Resolve authoritative TUB-D action
    -- --------------------------------------------------------

    select aq.*
    into v_action
    from public.action_queue aq
    where aq.action_id =
          upper(btrim(p_action_id))
      and aq.organization_id =
          v_enrollment.organization_id
      and aq.environment is not distinct from
          v_enrollment.environment
      and aq.action_type =
          'customer_guided_action'
      and aq.source =
          'GH-IL-LAUNCH-008'
      and aq.metadata ->> 'enrollment_key' =
          v_enrollment.enrollment_key
      and aq.metadata ->> 'guided_action_key' =
          'COLLECT-TUB-D-SOURCES'
      and aq.metadata ->> 'expected_evidence_type' =
          'source_and_evidence_inventory'
    for update;

    if not found then
        raise exception
            'The TUB-D action does not exist or is not authorized for this enrollment.';
    end if;

    if v_action.action_id <>
       coalesce(
           v_enrollment.metadata
               ->> 'current_guided_action_id',
           ''
       )
       or v_action.action_id <>
          coalesce(
              v_enrollment.metadata
                  ->> 'selected_tub_action_id',
              ''
          )
    then
        raise exception
            'TUB-D action does not match the enrollment action authority.';
    end if;

    -- --------------------------------------------------------
    -- Resolve authoritative TUB-D packet
    -- --------------------------------------------------------

    select tep.*
    into v_packet
    from public.tub_entry_packets tep
    where tep.packet_id =
          v_action.metadata ->> 'tub_packet_id'
      and tep.packet_id =
          v_enrollment.metadata
              ->> 'selected_tub_packet_id'
      and tep.submission_id =
          v_action.submission_id
      and tep.environment is not distinct from
          v_enrollment.environment
    for update;

    if not found then
        raise exception
            'The authorized TUB-D packet does not exist.';
    end if;

    if v_packet.packet_status <>
       'draft_pending_review'
       or v_packet.primary_collection_path <>
          'TUB-D / Source and Evidence Organization'
       or v_packet.readiness_outcome <>
          'selected_for_source_evidence_collection'
    then
        raise exception
            'The TUB-D packet is not ready for customer inventory submission.';
    end if;

    -- --------------------------------------------------------
    -- Deterministic identities and serialization
    -- --------------------------------------------------------

    v_submission_id :=
        'SUB-IL-30D-TUB-D-SOURCES-' ||
        v_enrollment.enrollment_key;

    v_review_id :=
        'RQ-IL-30D-TUB-D-SOURCES-' ||
        v_enrollment.enrollment_key;

    perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
            v_submission_id,
            0
        )
    );

    -- --------------------------------------------------------
    -- Idempotent replay before new-submission state gate
    -- --------------------------------------------------------

    select i.*
    into v_existing_submission
    from public.intake_submissions i
    where i.submission_id =
          v_submission_id;

    if found then
        if v_existing_submission.organization_id is distinct from
           v_enrollment.organization_id

           or v_existing_submission.contact_id is distinct from
              v_enrollment.primary_contact_id

           or v_existing_submission.environment is distinct from
              v_enrollment.environment

           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'enrollment_key',
                  ''
              ) <> v_enrollment.enrollment_key

           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'action_id',
                  ''
              ) <> v_action.action_id

           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'tub_packet_id',
                  ''
              ) <> v_packet.packet_id

           or coalesce(
                  v_existing_submission.raw_payload
                      -> 'source_inventory',
                  '[]'::jsonb
              ) <> v_source_inventory

           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'missing_sources',
                  ''
              ) <> coalesce(v_missing_sources, '')

           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'customer_note',
                  ''
              ) <> coalesce(v_customer_note, '')

           or coalesce(
                  v_existing_submission.raw_payload
                      ->> 'confidence',
                  ''
              ) <> coalesce(v_confidence, '')
        then
            raise exception
                'TUB-D inventory replay conflicts with the existing submission.';
        end if;

        select rq.*
        into v_existing_review
        from public.review_queue rq
        where rq.review_id =
              v_review_id
          and rq.submission_id =
              v_submission_id
          and rq.packet_id =
              v_packet.packet_id;

        if not found then
            raise exception
                'Existing TUB-D inventory submission has no linked review.';
        end if;

        if v_action.status <> 'Submitted'
           or v_enrollment.current_step_key <>
              '30-DAY-PATH'
           or v_enrollment.next_step_key <>
              'GUIDED-ACTION-REVIEW'
           or coalesce(
                  v_enrollment.metadata
                      ->> 'current_guided_action_id',
                  ''
              ) <> v_action.action_id
        then
            raise exception
                'Existing TUB-D inventory submission state is inconsistent.';
        end if;

        return query
        select
            v_enrollment.enrollment_key,
            v_action.action_id,
            v_packet.packet_id,
            v_existing_submission.submission_id,
            v_existing_review.review_id,
            v_action.status,
            v_existing_review.status,
            v_enrollment.next_step_key,
            'existing_tub_d_inventory_submission_returned'::text,
            true;

        return;
    end if;

    -- --------------------------------------------------------
    -- New-submission eligibility only
    -- --------------------------------------------------------

    if v_enrollment.current_step_key <>
       '30-DAY-PATH'
       or v_enrollment.next_step_key <>
          'COLLECT-TUB-D-SOURCES'
       or v_enrollment.progress_percent <> 50.00
    then
        raise exception
            'Enrollment is not awaiting the TUB-D source inventory.';
    end if;

    if v_action.status <> 'Open' then
        raise exception
            'Only an open TUB-D action may receive its first submission.';
    end if;

    -- --------------------------------------------------------
    -- Resolve original intake for established customer fields
    -- --------------------------------------------------------

    select i.*
    into v_original_intake
    from public.intake_submissions i
    where i.submission_id =
          v_enrollment.intake_submission_id;

    if not found then
        raise exception
            'The enrollment intake submission does not exist.';
    end if;

    if v_original_intake.organization_id is distinct from
       v_enrollment.organization_id
       or v_original_intake.contact_id is distinct from
          v_enrollment.primary_contact_id
       or v_original_intake.environment is distinct from
          v_enrollment.environment
    then
        raise exception
            'The original intake tenant linkage is inconsistent.';
    end if;

    -- --------------------------------------------------------
    -- Create governed inventory submission
    -- --------------------------------------------------------

    insert into public.intake_submissions (
        submission_id,
        submitted_at,
        form_version,
        organization_id,
        contact_id,
        business_name,
        contact_name,
        email,
        phone,
        location_or_service_area,
        business_stage,
        path_self_select,
        industry,
        team_size,
        operating_model,
        primary_concern,
        urgency,
        public_presence_status,
        digital_ai_status,
        professional_support_flags,
        sharing_level,
        ai_use_permission,
        message,
        consent_acknowledged,
        routing_status,
        notes,
        raw_payload,
        environment
    )
    values (
        v_submission_id,
        v_now,
        'GH-IL-LAUNCH-008-TUB-D-v0.1',
        v_enrollment.organization_id,
        v_enrollment.primary_contact_id,
        v_original_intake.business_name,
        v_original_intake.contact_name,
        v_original_intake.email,
        v_original_intake.phone,
        v_original_intake.location_or_service_area,
        v_original_intake.business_stage,
        'Invisible Ladder TUB-D Source and Evidence Inventory',
        v_original_intake.industry,
        v_original_intake.team_size,
        v_original_intake.operating_model,
        v_original_intake.primary_concern,
        v_original_intake.urgency,
        v_original_intake.public_presence_status,
        v_original_intake.digital_ai_status,
        v_original_intake.professional_support_flags,
        v_original_intake.sharing_level,
        v_original_intake.ai_use_permission,

        format(
            'Submitted a TUB-D Source and Evidence Inventory containing %s source item(s).',
            v_source_count
        ),

        true,
        'Under Review',
        'Created by submit_first_tub_d_source_inventory.',

        jsonb_build_object(
            'source',
            'tub_d_source_inventory',

            'launch_gate',
            'GH-IL-LAUNCH-008',

            'enrollment_id',
            v_enrollment.id,

            'enrollment_key',
            v_enrollment.enrollment_key,

            'organization_id',
            v_enrollment.organization_id,

            'user_profile_id',
            v_profile_id,

            'auth_user_id',
            auth.uid(),

            'action_id',
            v_action.action_id,

            'guided_action_key',
            'COLLECT-TUB-D-SOURCES',

            'expected_evidence_type',
            'source_and_evidence_inventory',

            'tub_template_key',
            v_action.metadata ->> 'tub_template_key',

            'tub_template_version',
            v_action.metadata ->> 'tub_template_version',

            'tub_packet_id',
            v_packet.packet_id,

            'source_inventory',
            v_source_inventory,

            'source_count',
            v_source_count,

            'missing_sources',
            v_missing_sources,

            'customer_note',
            v_customer_note,

            'confidence',
            v_confidence,

            'submitted_at',
            v_now,

            'provenance',
            'authenticated_customer_submission',

            'governance_state',
            'customer_submitted_pending_human_review'
        ),

        v_enrollment.environment
    )
    returning *
    into v_existing_submission;

    -- --------------------------------------------------------
    -- Create linked human review
    -- --------------------------------------------------------

    insert into public.review_queue (
        review_id,
        submission_id,
        packet_id,
        review_type,
        priority,
        reason,
        owner_or_reviewer,
        status,
        due_date,
        decision,
        decision_date,
        notes,
        environment
    )
    values (
        v_review_id,
        v_submission_id,
        v_packet.packet_id,

        'TUB-D Source and Evidence Inventory Review',

        'Normal',

        'Authenticated customer source inventory requires human validation before TUB completion, knowledge promotion, or artifact revision.',

        null,
        'pending',
        current_date + 7,
        null,
        null,

        format(
            'Review TUB-D inventory submission %s for packet %s, action %s, and enrollment %s. Validate source identity, ownership, access, currency, confidence, contradictions, missing sources, and approved downstream uses. Do not promote unreviewed claims into governed knowledge.',
            v_submission_id,
            v_packet.packet_id,
            v_action.action_id,
            v_enrollment.enrollment_key
        ),

        v_enrollment.environment
    )
    returning *
    into v_existing_review;

    -- --------------------------------------------------------
    -- Advance existing action and enrollment
    -- --------------------------------------------------------

    update public.action_queue aq
    set
        status =
            'Submitted',

        metadata =
            coalesce(aq.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'inventory_submission_id',
                v_submission_id,

                'inventory_review_id',
                v_review_id,

                'inventory_source_count',
                v_source_count,

                'inventory_submitted_at',
                v_now
            ),

        updated_at =
            v_now

    where aq.id =
          v_action.id
    returning *
    into v_action;

    update public.program_enrollments pe
    set
        next_step_key =
            'GUIDED-ACTION-REVIEW',

        progress_percent =
            greatest(pe.progress_percent, 55),

        metadata =
            coalesce(pe.metadata, '{}'::jsonb)
            || jsonb_build_object(
                'current_guided_action_id',
                v_action.action_id,

                'current_guided_action_key',
                'COLLECT-TUB-D-SOURCES',

                'tub_d_inventory_submission_id',
                v_submission_id,

                'tub_d_inventory_review_id',
                v_review_id,

                'tub_d_inventory_source_count',
                v_source_count,

                'tub_d_inventory_submitted_at',
                v_now,

                'tub_d_inventory_review_status',
                'pending'
            ),

        updated_at =
            v_now

    where pe.id =
          v_enrollment.id
    returning *
    into v_enrollment;

    -- --------------------------------------------------------
    -- Audit evidence
    -- --------------------------------------------------------

    insert into public.audit_log (
        actor,
        action,
        entity_type,
        entity_id,
        before_value,
        after_value,
        environment
    )
    values (
        auth.uid()::text,

        'tub_d_source_inventory_submitted',

        'action_queue',

        v_action.action_id,

        jsonb_build_object(
            'status',
            'Open',

            'next_step_key',
            'COLLECT-TUB-D-SOURCES',

            'progress_percent',
            50
        ),

        jsonb_build_object(
            'status',
            v_action.status,

            'tub_packet_id',
            v_packet.packet_id,

            'inventory_submission_id',
            v_submission_id,

            'review_id',
            v_review_id,

            'source_count',
            v_source_count,

            'next_step_key',
            v_enrollment.next_step_key,

            'progress_percent',
            v_enrollment.progress_percent
        ),

        v_enrollment.environment
    );

    return query
    select
        v_enrollment.enrollment_key,
        v_action.action_id,
        v_packet.packet_id,
        v_existing_submission.submission_id,
        v_existing_review.review_id,
        v_action.status,
        v_existing_review.status,
        v_enrollment.next_step_key,
        'tub_d_inventory_submitted'::text,
        false;
end;
$$;


ALTER FUNCTION "public"."submit_first_tub_d_source_inventory"("p_enrollment_key" "text", "p_action_id" "text", "p_source_inventory" "jsonb", "p_missing_sources" "text", "p_customer_note" "text", "p_confidence" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."validate_automation_execution_context"("p_work_queue_id" "text", "p_worker_name" "text") RETURNS TABLE("work_queue_id" "text", "execution_key" "text", "validation_passed" boolean, "validation_message" "text", "queue_is_claimed" boolean, "execution_is_running" boolean, "event_is_active" boolean, "rule_is_active" boolean, "action_is_active" boolean, "environment_matches" boolean)
    LANGUAGE "sql" STABLE
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$

SELECT

    q.work_queue_id,

    e.execution_key,

    (
        q.queue_status='claimed'
        AND
        e.execution_status='running'
        AND
        ev.is_active
        AND
        r.is_active
        AND
        a.is_active
        AND
        (
            r.environment='all'
            OR
            r.environment=e.environment
        )
    ) AS validation_passed,

    CASE

        WHEN q.queue_status<>'claimed'
            THEN 'Queue item is not claimed.'

        WHEN e.execution_status<>'running'
            THEN 'Execution is not running.'

        WHEN NOT ev.is_active
            THEN 'Automation event is inactive.'

        WHEN NOT r.is_active
            THEN 'Automation rule is inactive.'

        WHEN NOT a.is_active
            THEN 'Automation action is inactive.'

        WHEN NOT (
            r.environment='all'
            OR
            r.environment=e.environment
        )
            THEN 'Rule environment does not match execution environment.'

        ELSE
            'Execution context validated.'

    END,

    q.queue_status='claimed',

    e.execution_status='running',

    ev.is_active,

    r.is_active,

    a.is_active,

    (
        r.environment='all'
        OR
        r.environment=e.environment
    )

FROM public.platform_automation_work_queue q

JOIN public.platform_automation_executions e
ON e.execution_key=q.execution_key

JOIN public.platform_automation_events ev
ON ev.event_key=e.event_key

JOIN public.platform_automation_rules r
ON r.rule_key=e.rule_key

JOIN public.platform_automation_actions a
ON a.action_key=e.action_key

WHERE q.work_queue_id=p_work_queue_id
AND q.worker_name=p_worker_name;

$$;


ALTER FUNCTION "public"."validate_automation_execution_context"("p_work_queue_id" "text", "p_worker_name" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."validate_checkout_policy_acceptance_links"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_policy public.commercial_policy_versions%rowtype;
    v_enrollment public.program_enrollments%rowtype;
begin
    select cpv.*
    into v_policy
    from public.commercial_policy_versions cpv
    where cpv.id = new.policy_version_id;

    if not found then
        raise exception
            'Checkout policy version does not exist.';
    end if;

    if v_policy.policy_status <> 'active'
       or v_policy.effective_at is null
       or v_policy.effective_at > now()
    then
        raise exception
            'Checkout acceptance requires a currently effective active policy version.';
    end if;

    if v_policy.environment <> new.environment then
        raise exception
            'Policy and acceptance environments must match.';
    end if;

    select pe.*
    into v_enrollment
    from public.program_enrollments pe
    where pe.id = new.enrollment_id;

    if not found then
        raise exception
            'Checkout acceptance enrollment does not exist.';
    end if;

    if v_enrollment.organization_id <> new.organization_id then
        raise exception
            'Checkout acceptance organization must match the enrollment organization.';
    end if;

    if v_enrollment.user_profile_id <> new.user_profile_id then
        raise exception
            'Checkout acceptance profile must match the enrollment profile.';
    end if;

    if v_enrollment.purchase_key <> new.purchase_key then
        raise exception
            'Checkout acceptance purchase key must match the enrollment purchase key.';
    end if;

    if v_enrollment.environment <> new.environment then
        raise exception
            'Checkout acceptance environment must match the enrollment environment.';
    end if;

    if new.policy_version_key_snapshot <>
       v_policy.policy_version_key
       or new.policy_title_snapshot <>
          v_policy.policy_title
       or new.acknowledgment_text_snapshot <>
          v_policy.checkout_acknowledgment_text
    then
        raise exception
            'Checkout acceptance snapshots must match the accepted policy version.';
    end if;

    return new;
end;
$$;


ALTER FUNCTION "public"."validate_checkout_policy_acceptance_links"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."validate_customer_artifact_delivery_links"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public'
    AS $$
declare
    v_enrollment public.program_enrollments%rowtype;
    v_artifact public.platform_artifacts%rowtype;
    v_version public.platform_artifact_versions%rowtype;
begin
    select *
    into v_enrollment
    from public.program_enrollments
    where id = new.enrollment_id;

    if not found then
        raise exception
            'Customer artifact delivery enrollment does not exist.';
    end if;

    if v_enrollment.organization_id <> new.organization_id then
        raise exception
            'Customer artifact delivery organization must match the enrollment organization.';
    end if;

    if v_enrollment.environment <> new.environment then
        raise exception
            'Customer artifact delivery environment must match the enrollment environment.';
    end if;

    if v_enrollment.enrollment_status <> 'active'
       or v_enrollment.payment_status <> 'verified'
    then
        raise exception
            'Customer artifact delivery requires an active, payment-verified enrollment.';
    end if;

    select *
    into v_artifact
    from public.platform_artifacts
    where id = new.artifact_id;

    if not found then
        raise exception
            'Customer artifact delivery artifact does not exist.';
    end if;

    if v_artifact.environment <> new.environment then
        raise exception
            'Customer artifact delivery artifact environment does not match.';
    end if;

    if v_artifact.artifact_status <> 'active' then
        raise exception
            'Customer artifact delivery requires an active artifact.';
    end if;

    select *
    into v_version
    from public.platform_artifact_versions
    where id = new.artifact_version_id;

    if not found then
        raise exception
            'Customer artifact delivery artifact version does not exist.';
    end if;

    if v_version.artifact_id <> new.artifact_id then
        raise exception
            'Customer artifact delivery version must belong to the selected artifact.';
    end if;

    if v_version.environment <> new.environment then
        raise exception
            'Customer artifact delivery version environment does not match.';
    end if;

    if new.customer_visible
       or new.delivery_status in ('available', 'delivered')
    then
        if not v_version.is_current
           or v_version.version_status <> 'current'
        then
            raise exception
                'Customer-visible delivery requires the current artifact version.';
        end if;

        if v_version.artifact_uri is null
           or btrim(v_version.artifact_uri) = ''
        then
            raise exception
                'Customer-visible delivery requires a non-empty artifact URI.';
        end if;
    end if;

    return new;
end;
$$;


ALTER FUNCTION "public"."validate_customer_artifact_delivery_links"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."validate_paya_postback_basic_auth"("p_authorization_header" "text") RETURNS boolean
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'pg_catalog', 'public', 'vault', 'extensions'
    AS $$
declare
    v_encoded text;
    v_decoded text;
    v_separator_position integer;

    v_supplied_username text;
    v_supplied_password text;

    v_secret_text text;
    v_secret_json jsonb;
    v_expected_username text;
    v_expected_password text;

    v_supplied_digest bytea;
    v_expected_digest bytea;
begin
    if p_authorization_header is null
       or btrim(p_authorization_header) = ''
       or left(btrim(p_authorization_header), 6) <> 'Basic '
    then
        return false;
    end if;

    v_encoded :=
        btrim(
            substring(
                btrim(p_authorization_header)
                from 7
            )
        );

    if v_encoded = '' then
        return false;
    end if;

    begin
        v_decoded :=
            pg_catalog.convert_from(
                pg_catalog.decode(v_encoded, 'base64'),
                'UTF8'
            );
    exception
        when others then
            return false;
    end;

    v_separator_position :=
        pg_catalog.strpos(v_decoded, ':');

    if v_separator_position <= 1 then
        return false;
    end if;

    v_supplied_username :=
        substring(
            v_decoded
            from 1
            for v_separator_position - 1
        );

    v_supplied_password :=
        substring(
            v_decoded
            from v_separator_position + 1
        );

    if v_supplied_username = ''
       or v_supplied_password = ''
    then
        return false;
    end if;

    select ds.decrypted_secret
    into v_secret_text
    from vault.decrypted_secrets ds
    where ds.name = 'paya_test_webhook_secret';

    if not found
       or v_secret_text is null
       or btrim(v_secret_text) = ''
    then
        return false;
    end if;

    begin
        v_secret_json := v_secret_text::jsonb;
    exception
        when others then
            return false;
    end;

    v_expected_username :=
        v_secret_json ->> 'basic_auth_username';

    v_expected_password :=
        v_secret_json ->> 'basic_auth_password';

    if v_expected_username is null
       or v_expected_password is null
       or v_expected_username = ''
       or v_expected_password = ''
    then
        return false;
    end if;

    /*
     * Build the comparison input directly as bytea so a zero-byte
     * separator can be used without creating an invalid text value.
     */
    v_supplied_digest :=
        extensions.digest(
            pg_catalog.convert_to(
                v_supplied_username,
                'UTF8'
            )
            ||
            pg_catalog.decode('00', 'hex')
            ||
            pg_catalog.convert_to(
                v_supplied_password,
                'UTF8'
            ),
            'sha256'
        );

    v_expected_digest :=
        extensions.digest(
            pg_catalog.convert_to(
                v_expected_username,
                'UTF8'
            )
            ||
            pg_catalog.decode('00', 'hex')
            ||
            pg_catalog.convert_to(
                v_expected_password,
                'UTF8'
            ),
            'sha256'
        );

    return v_supplied_digest = v_expected_digest;
end;
$$;


ALTER FUNCTION "public"."validate_paya_postback_basic_auth"("p_authorization_header" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."validate_payment_transaction_enrollment"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
    v_purchase_key text;
    v_organization_id uuid;
    v_price_amount numeric(12,2);
    v_currency_code text;
begin
    select
        e.purchase_key,
        e.organization_id,
        e.price_amount,
        e.currency_code
    into
        v_purchase_key,
        v_organization_id,
        v_price_amount,
        v_currency_code
    from public.program_enrollments e
    where e.id = new.enrollment_id;

    if not found then
        raise exception
            'Payment transaction enrollment does not exist.';
    end if;

    if new.purchase_key <> v_purchase_key then
        raise exception
            'Payment purchase key does not match the enrollment.';
    end if;

    if new.organization_id <> v_organization_id then
        raise exception
            'Payment organization does not match the enrollment.';
    end if;

    if new.currency_code <> v_currency_code then
        raise exception
            'Payment currency does not match the frozen enrollment currency.';
    end if;

    if new.transaction_type in ('sale', 'verification')
       and new.amount <> v_price_amount
    then
        raise exception
            'Payment amount does not match the frozen enrollment price.';
    end if;

    if new.transaction_type in ('refund', 'void')
       and new.amount > v_price_amount
    then
        raise exception
            'Refund or void amount cannot exceed the frozen enrollment price.';
    end if;

    return new;
end;
$$;


ALTER FUNCTION "public"."validate_payment_transaction_enrollment"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."validate_program_enrollment_tenant_links"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
    if not exists (
        select 1
        from public.organization_memberships m
        where m.organization_id = new.organization_id
          and m.user_profile_id = new.user_profile_id
          and m.membership_status = 'active'
    ) then
        raise exception
            'Enrollment profile must have an active membership in the enrollment organization.';
    end if;

    if new.primary_contact_id is not null
       and not exists (
            select 1
            from public.contacts c
            where c.id = new.primary_contact_id
              and c.organization_id = new.organization_id
       )
    then
        raise exception
            'Enrollment contact must belong to the enrollment organization.';
    end if;

    if new.intake_submission_id is not null
       and not exists (
            select 1
            from public.intake_submissions i
            where i.submission_id = new.intake_submission_id
              and i.organization_id = new.organization_id
              and (
                    new.primary_contact_id is null
                    or i.contact_id = new.primary_contact_id
              )
       )
    then
        raise exception
            'Enrollment intake must belong to the enrollment organization and contact.';
    end if;

    return new;
end;
$$;


ALTER FUNCTION "public"."validate_program_enrollment_tenant_links"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."verify_payment_and_activate_enrollment"("p_idempotency_key" "text", "p_processor_event_id" "text", "p_processor_transaction_id" "text", "p_processor_status" "text", "p_processor_response_code" "text", "p_processor_response_message" "text", "p_raw_callback" "jsonb" DEFAULT '{}'::"jsonb") RETURNS TABLE("payment_key" "text", "enrollment_key" "text", "processing_result" "text", "payment_status" "text", "enrollment_status" "text")
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
    v_payment public.payment_transactions%rowtype;
    v_enrollment public.program_enrollments%rowtype;
begin
    if p_idempotency_key is null
       or btrim(p_idempotency_key) = ''
    then
        raise exception 'Idempotency key is required.';
    end if;

    if p_processor_event_id is null
       or btrim(p_processor_event_id) = ''
    then
        raise exception 'Processor event ID is required.';
    end if;

    if p_processor_transaction_id is null
       or btrim(p_processor_transaction_id) = ''
    then
        raise exception 'Processor transaction ID is required.';
    end if;

    select p.*
    into v_payment
    from public.payment_transactions p
    where p.idempotency_key = p_idempotency_key
    for update;

    if not found then
        raise exception
            'No payment transaction exists for the supplied idempotency key.';
    end if;

    select e.*
    into v_enrollment
    from public.program_enrollments e
    where e.id = v_payment.enrollment_id
    for update;

    if not found then
        raise exception
            'The payment transaction enrollment does not exist.';
    end if;

    if v_payment.processor_key <> 'PAYA' then
        raise exception
            'The payment transaction is not assigned to PAYA.';
    end if;

    if v_payment.transaction_type <> 'sale' then
        raise exception
            'Only sale transactions may activate an enrollment.';
    end if;

    -- ========================================================
    -- Idempotent replay
    -- ========================================================

    if v_payment.transaction_status = 'verified' then

        if v_payment.processor_event_id
               is distinct from p_processor_event_id
           or v_payment.processor_transaction_id
               is distinct from p_processor_transaction_id
        then
            raise exception
                'Verified payment replay does not match the stored processor identity.';
        end if;

        if v_enrollment.payment_status <> 'verified'
           or v_enrollment.enrollment_status <> 'active'
           or v_enrollment.activated_at is null
        then
            raise exception
                'Verified payment and enrollment state are inconsistent.';
        end if;

        return query
        select
            v_payment.payment_key,
            v_enrollment.enrollment_key,
            'already_verified'::text,
            v_enrollment.payment_status,
            v_enrollment.enrollment_status;

        return;
    end if;

    if v_payment.transaction_status not in (
        'created',
        'pending'
    ) then
        raise exception
            'Payment transaction is not eligible for verification.';
    end if;

    -- ========================================================
    -- Prevent processor identity reuse
    -- ========================================================

    if exists (
        select 1
        from public.payment_transactions p
        where p.id <> v_payment.id
          and p.processor_key = v_payment.processor_key
          and p.processor_event_id = p_processor_event_id
    ) then
        raise exception
            'Processor event ID has already been used.';
    end if;

    if exists (
        select 1
        from public.payment_transactions p
        where p.id <> v_payment.id
          and p.processor_key = v_payment.processor_key
          and p.processor_transaction_id =
              p_processor_transaction_id
          and p.transaction_type = 'sale'
    ) then
        raise exception
            'Processor transaction ID has already been used for a sale.';
    end if;

    -- ========================================================
    -- Record verified processor evidence
    -- ========================================================

    update public.payment_transactions p
    set
        transaction_status = 'verified',
        processor_event_id = p_processor_event_id,
        processor_transaction_id =
            p_processor_transaction_id,
        processor_status = p_processor_status,
        processor_response_code =
            p_processor_response_code,
        processor_response_message =
            p_processor_response_message,
        verified_at = now(),
        processed_at = now(),
        raw_callback = coalesce(
            p_raw_callback,
            '{}'::jsonb
        )
    where p.id = v_payment.id
    returning p.*
    into v_payment;

    -- ========================================================
    -- Activate exactly the linked enrollment
    --
    -- Every right-side and WHERE reference is qualified with e
    -- to avoid collision with RETURNS TABLE output variables.
    -- ========================================================

    update public.program_enrollments e
    set
        payment_status = 'verified',
        enrollment_status = 'active',
        activated_at = coalesce(e.activated_at, now()),
        started_at = coalesce(e.started_at, now()),

        current_step_key = case
            when e.intake_status in (
                'submitted',
                'under_review',
                'changes_requested',
                'approved'
            )
            then 'ADMIN-REVIEW'
            else 'ONBOARDING-INTAKE'
        end,

        next_step_key = case
            when e.intake_status in (
                'submitted',
                'under_review',
                'changes_requested',
                'approved'
            )
            then 'STARTING-POINT-REPORT'
            else 'ADMIN-REVIEW'
        end,

        progress_percent = greatest(
            e.progress_percent,
            case
                when e.intake_status in (
                    'submitted',
                    'under_review',
                    'changes_requested',
                    'approved'
                )
                then 20.00
                else 10.00
            end
        ),

        metadata = e.metadata || jsonb_build_object(
            'verified_payment_key',
            v_payment.payment_key,
            'payment_verified_at',
            now()
        )

    where e.id = v_enrollment.id
      and e.enrollment_status = 'pending_payment'
      and e.payment_status in ('unpaid', 'pending')
      and e.activated_at is null

    returning e.*
    into v_enrollment;

    if not found then
        raise exception
            'Enrollment was not eligible for payment activation.';
    end if;

    return query
    select
        v_payment.payment_key,
        v_enrollment.enrollment_key,
        'verified_and_activated'::text,
        v_enrollment.payment_status,
        v_enrollment.enrollment_status;
end;
$$;


ALTER FUNCTION "public"."verify_payment_and_activate_enrollment"("p_idempotency_key" "text", "p_processor_event_id" "text", "p_processor_transaction_id" "text", "p_processor_status" "text", "p_processor_response_code" "text", "p_processor_response_message" "text", "p_raw_callback" "jsonb") OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."acceptance_matrix" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "test_id" "text" NOT NULL,
    "area" "text",
    "scenario" "text",
    "expected_result" "text",
    "status" "text",
    "owner" "text",
    "last_run" timestamp with time zone,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."acceptance_matrix" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."action_queue" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "action_id" "text" NOT NULL,
    "submission_id" "text",
    "organization_id" "uuid",
    "action_type" "text" NOT NULL,
    "title" "text" NOT NULL,
    "description" "text",
    "priority" "text",
    "status" "text" DEFAULT 'Open'::"text" NOT NULL,
    "assigned_to" "text",
    "due_at" timestamp with time zone,
    "source" "text",
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."action_queue" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."audit_log" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "actor" "text",
    "action" "text" NOT NULL,
    "entity_type" "text",
    "entity_id" "text",
    "before_value" "jsonb",
    "after_value" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."audit_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."checkout_policy_acceptances" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "acceptance_key" "text" NOT NULL,
    "policy_version_id" "uuid" NOT NULL,
    "enrollment_id" "uuid" NOT NULL,
    "organization_id" "uuid" NOT NULL,
    "user_profile_id" "uuid" NOT NULL,
    "purchase_key" "text" NOT NULL,
    "policy_version_key_snapshot" "text" NOT NULL,
    "policy_title_snapshot" "text" NOT NULL,
    "acknowledgment_text_snapshot" "text" NOT NULL,
    "acceptance_method" "text" NOT NULL,
    "accepted_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "accepted_by" "text",
    "environment" "text" NOT NULL,
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_checkout_policy_acceptance_key" CHECK ((("btrim"("acceptance_key") <> ''::"text") AND ("acceptance_key" = "upper"("acceptance_key")) AND ("acceptance_key" ~ '^CPA-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_checkout_policy_acceptance_method" CHECK (("acceptance_method" = ANY (ARRAY['hosted_checkout'::"text", 'manual_controlled_test'::"text", 'admin_recorded'::"text"]))),
    CONSTRAINT "chk_checkout_policy_purchase_key" CHECK ((("btrim"("purchase_key") <> ''::"text") AND ("purchase_key" = "upper"("purchase_key")) AND ("purchase_key" ~ '^PUR-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_checkout_policy_snapshots" CHECK ((("btrim"("policy_version_key_snapshot") <> ''::"text") AND ("btrim"("policy_title_snapshot") <> ''::"text") AND ("btrim"("acknowledgment_text_snapshot") <> ''::"text")))
);


ALTER TABLE "public"."checkout_policy_acceptances" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."collection_paths" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "path_key" "text" NOT NULL,
    "path_name" "text" NOT NULL,
    "path_purpose" "text",
    "audience" "text",
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "review_required" boolean DEFAULT true NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."collection_paths" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."commercial_policy_versions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "policy_version_key" "text" NOT NULL,
    "policy_key" "text" NOT NULL,
    "version_label" "text" NOT NULL,
    "policy_title" "text" NOT NULL,
    "public_summary" "text" NOT NULL,
    "full_policy_text" "text" NOT NULL,
    "checkout_acknowledgment_text" "text" NOT NULL,
    "policy_status" "text" DEFAULT 'draft'::"text" NOT NULL,
    "effective_at" timestamp with time zone,
    "superseded_at" timestamp with time zone,
    "retired_at" timestamp with time zone,
    "approved_by" "text",
    "approved_at" timestamp with time zone,
    "environment" "text" NOT NULL,
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_commercial_policy_active" CHECK ((("policy_status" <> 'active'::"text") OR (("effective_at" IS NOT NULL) AND ("approved_by" IS NOT NULL) AND ("btrim"("approved_by") <> ''::"text") AND ("approved_at" IS NOT NULL) AND ("superseded_at" IS NULL) AND ("retired_at" IS NULL)))),
    CONSTRAINT "chk_commercial_policy_key" CHECK ((("btrim"("policy_key") <> ''::"text") AND ("policy_key" = "upper"("policy_key")) AND ("policy_key" ~ '^[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_commercial_policy_retired" CHECK ((("policy_status" <> 'retired'::"text") OR ("retired_at" IS NOT NULL))),
    CONSTRAINT "chk_commercial_policy_status" CHECK (("policy_status" = ANY (ARRAY['draft'::"text", 'active'::"text", 'superseded'::"text", 'retired'::"text"]))),
    CONSTRAINT "chk_commercial_policy_superseded" CHECK ((("policy_status" <> 'superseded'::"text") OR ("superseded_at" IS NOT NULL))),
    CONSTRAINT "chk_commercial_policy_text" CHECK ((("btrim"("policy_title") <> ''::"text") AND ("btrim"("public_summary") <> ''::"text") AND ("btrim"("full_policy_text") <> ''::"text") AND ("btrim"("checkout_acknowledgment_text") <> ''::"text"))),
    CONSTRAINT "chk_commercial_policy_version_key" CHECK ((("btrim"("policy_version_key") <> ''::"text") AND ("policy_version_key" = "upper"("policy_version_key")) AND ("policy_version_key" ~ '^POL-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_commercial_policy_version_label" CHECK (("btrim"("version_label") <> ''::"text"))
);


ALTER TABLE "public"."commercial_policy_versions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."contacts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "organization_id" "uuid",
    "contact_name" "text" NOT NULL,
    "email" "text",
    "phone" "text",
    "preferred_contact_method" "text",
    "role" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."contacts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."context_chunks" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "organization_id" "uuid",
    "source_document_id" "uuid",
    "knowledge_item_id" "uuid",
    "chunk_title" "text",
    "chunk_text" "text" NOT NULL,
    "chunk_order" integer,
    "token_estimate" integer,
    "embedding_model" "text",
    "embedding_status" "text" DEFAULT 'Not Embedded'::"text" NOT NULL,
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."context_chunks" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."coreflow_handoffs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "handoff_id" "text" NOT NULL,
    "submission_id" "text",
    "packet_id" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "organization_name" "text",
    "contact_name" "text",
    "email" "text",
    "path" "text",
    "readiness_outcome" "text",
    "coreflow_record_status" "text" DEFAULT 'Pending'::"text" NOT NULL,
    "task_status" "text",
    "report_queue_status" "text",
    "follow_up_status" "text",
    "dashboard_status" "text",
    "assigned_to" "text",
    "notes" "text",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."coreflow_handoffs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."coreflow_step_actions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "step_id" "uuid" NOT NULL,
    "action_key" "text" NOT NULL,
    "action_name" "text" NOT NULL,
    "action_type" "text",
    "action_purpose" "text",
    "creates_record_type" "text",
    "review_required" boolean DEFAULT true NOT NULL,
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."coreflow_step_actions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."coreflow_steps" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "template_version_id" "uuid" NOT NULL,
    "step_key" "text" NOT NULL,
    "step_name" "text" NOT NULL,
    "step_purpose" "text",
    "sequence_number" integer DEFAULT 0 NOT NULL,
    "tub_dependency" "text",
    "input_context" "text",
    "output_record" "text",
    "automation_level" "text" DEFAULT 'Manual / Review First'::"text" NOT NULL,
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."coreflow_steps" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."coreflow_template_versions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "template_id" "uuid" NOT NULL,
    "version_label" "text" NOT NULL,
    "version_status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "launch_rule" "text",
    "tub_dependency_rule" "text",
    "core_rule" "text",
    "source_summary" "text",
    "created_by" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."coreflow_template_versions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."coreflow_templates" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "template_key" "text" NOT NULL,
    "template_name" "text" NOT NULL,
    "purpose" "text",
    "owner" "text",
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "source_document_id" "uuid",
    "approval_status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."coreflow_templates" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."customer_artifact_deliveries" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "delivery_key" "text" NOT NULL,
    "enrollment_id" "uuid" NOT NULL,
    "organization_id" "uuid" NOT NULL,
    "artifact_id" "uuid" NOT NULL,
    "artifact_version_id" "uuid" NOT NULL,
    "delivery_type" "text" NOT NULL,
    "delivery_status" "text" DEFAULT 'pending_review'::"text" NOT NULL,
    "customer_visible" boolean DEFAULT false NOT NULL,
    "approved_by" "text",
    "approved_at" timestamp with time zone,
    "made_available_at" timestamp with time zone,
    "delivered_at" timestamp with time zone,
    "replaced_at" timestamp with time zone,
    "revoked_at" timestamp with time zone,
    "notes" "text",
    "environment" "text" NOT NULL,
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_customer_artifact_delivery_approval" CHECK ((("delivery_status" = 'pending_review'::"text") OR (("approved_by" IS NOT NULL) AND ("btrim"("approved_by") <> ''::"text") AND ("approved_at" IS NOT NULL)))),
    CONSTRAINT "chk_customer_artifact_delivery_available" CHECK ((("delivery_status" <> ALL (ARRAY['available'::"text", 'delivered'::"text"])) OR ("made_available_at" IS NOT NULL))),
    CONSTRAINT "chk_customer_artifact_delivery_delivered" CHECK ((("delivery_status" <> 'delivered'::"text") OR ("delivered_at" IS NOT NULL))),
    CONSTRAINT "chk_customer_artifact_delivery_key" CHECK ((("btrim"("delivery_key") <> ''::"text") AND ("delivery_key" = "upper"("delivery_key")) AND ("delivery_key" ~ '^CAD-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_customer_artifact_delivery_replaced" CHECK ((("delivery_status" <> 'replaced'::"text") OR ("replaced_at" IS NOT NULL))),
    CONSTRAINT "chk_customer_artifact_delivery_revoked" CHECK ((("delivery_status" <> 'revoked'::"text") OR ("revoked_at" IS NOT NULL))),
    CONSTRAINT "chk_customer_artifact_delivery_status" CHECK (("delivery_status" = ANY (ARRAY['pending_review'::"text", 'approved'::"text", 'available'::"text", 'delivered'::"text", 'replaced'::"text", 'revoked'::"text"]))),
    CONSTRAINT "chk_customer_artifact_delivery_type" CHECK (("delivery_type" = ANY (ARRAY['starting_point_report'::"text", 'program_deliverable'::"text"]))),
    CONSTRAINT "chk_customer_artifact_delivery_visibility" CHECK ((("customer_visible" = false) OR ("delivery_status" = ANY (ARRAY['available'::"text", 'delivered'::"text"]))))
);


ALTER TABLE "public"."customer_artifact_deliveries" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."dashboard_metrics" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "metric" "text" NOT NULL,
    "value" "text",
    "status" "text",
    "notes" "text",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."dashboard_metrics" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."debug_log" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "logged_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "level" "text",
    "event" "text",
    "submission_id" "text",
    "message" "text",
    "details" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."debug_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."diagnostic_path_rules" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "rule_key" "text" NOT NULL,
    "rule_name" "text" NOT NULL,
    "rule_purpose" "text",
    "input_field" "text",
    "input_value" "text",
    "recommended_path_key" "text",
    "review_required" boolean DEFAULT true NOT NULL,
    "priority" integer DEFAULT 0 NOT NULL,
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."diagnostic_path_rules" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."diagnostic_routing" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "submission_id" "text" NOT NULL,
    "routing_date" timestamp with time zone DEFAULT "now"() NOT NULL,
    "readiness_outcome" "text",
    "tubs_eligibility_status" "text",
    "primary_collection_path" "text",
    "collection_path_status" "text",
    "path_confidence" numeric(5,2),
    "operating_model_modifier" "text",
    "modifier_confidence" numeric(5,2),
    "priority_level" "text",
    "review_required" boolean DEFAULT false NOT NULL,
    "review_reason" "text",
    "recommended_next_step" "text",
    "owner_facing_summary" "text",
    "internal_notes" "text",
    "assigned_to" "text",
    "status" "text" DEFAULT 'New'::"text" NOT NULL,
    "paid_support_candidate" boolean DEFAULT false NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."diagnostic_routing" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."dope_content_runs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "organization_id" "uuid",
    "intake_submission_id" "uuid",
    "dope_profile_match_id" "uuid",
    "gemini_run_id" "uuid",
    "content_type" "text",
    "input_context" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "output_text" "text",
    "score_summary" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "review_status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "reviewer_notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."dope_content_runs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."dope_optimal_profiles" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "profile_set_id" "uuid",
    "category" "text" NOT NULL,
    "c_score" numeric(5,3) NOT NULL,
    "a_score" numeric(5,3) NOT NULL,
    "v_score" numeric(5,3) NOT NULL,
    "i_score" numeric(5,3) NOT NULL,
    "n_score" numeric(5,3) NOT NULL,
    "l_score" numeric(5,3) NOT NULL,
    "tempo_wpm" integer,
    "rhythm_var" numeric(5,3),
    "punct_bias" numeric(5,3),
    "len_penalty" numeric(5,3),
    "source_file_name" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."dope_optimal_profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."dope_profile_matches" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "organization_id" "uuid",
    "intake_submission_id" "uuid",
    "profile_set_id" "uuid",
    "selected_category" "text",
    "matched_profile_id" "uuid",
    "match_confidence" numeric(5,3),
    "match_reason" "text",
    "matched_by" "text" DEFAULT 'manual'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."dope_profile_matches" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."dope_profile_sets" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "profile_set_name" "text" NOT NULL,
    "version_label" "text" DEFAULT 'v1'::"text" NOT NULL,
    "source_file_name" "text",
    "source_notes" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."dope_profile_sets" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."gemini_runs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "run_id" "text" NOT NULL,
    "submission_id" "text",
    "organization_id" "uuid",
    "run_type" "text" NOT NULL,
    "model_name" "text",
    "prompt_version" "text",
    "input_payload" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "output_payload" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "output_text" "text",
    "status" "text" DEFAULT 'Queued'::"text" NOT NULL,
    "error_message" "text",
    "started_at" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."gemini_runs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."intake_submissions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "submission_id" "text" NOT NULL,
    "submitted_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "form_version" "text",
    "production_url" "text",
    "staging_url" "text",
    "page_url" "text",
    "user_agent" "text",
    "organization_id" "uuid",
    "contact_id" "uuid",
    "business_name" "text",
    "contact_name" "text",
    "email" "text",
    "phone" "text",
    "location_or_service_area" "text",
    "business_stage" "text",
    "path_self_select" "text",
    "industry" "text",
    "team_size" "text",
    "operating_model" "text",
    "primary_concern" "text",
    "urgency" "text",
    "public_presence_status" "text",
    "digital_ai_status" "text",
    "professional_support_flags" "text",
    "sharing_level" "text",
    "ai_use_permission" "text",
    "message" "text",
    "consent_acknowledged" boolean DEFAULT false NOT NULL,
    "routing_status" "text" DEFAULT 'New'::"text" NOT NULL,
    "notes" "text",
    "raw_payload" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."intake_submissions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."knowledge_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "organization_id" "uuid",
    "source_document_id" "uuid",
    "item_type" "text" DEFAULT 'note'::"text" NOT NULL,
    "category" "text",
    "question" "text",
    "answer" "text",
    "title" "text",
    "body" "text",
    "confidence" "text",
    "approval_status" "text" DEFAULT 'Needs Review'::"text" NOT NULL,
    "approved_by" "text",
    "approved_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."knowledge_items" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."organization_memberships" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "membership_key" "text" NOT NULL,
    "organization_id" "uuid" NOT NULL,
    "user_profile_id" "uuid" NOT NULL,
    "role_id" "uuid" NOT NULL,
    "membership_status" "text" DEFAULT 'invited'::"text" NOT NULL,
    "invited_at" timestamp with time zone,
    "activated_at" timestamp with time zone,
    "suspended_at" timestamp with time zone,
    "ended_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_organization_memberships_lifecycle" CHECK (((("membership_status" = 'invited'::"text") AND ("invited_at" IS NOT NULL) AND ("activated_at" IS NULL) AND ("suspended_at" IS NULL) AND ("ended_at" IS NULL)) OR (("membership_status" = 'active'::"text") AND ("activated_at" IS NOT NULL) AND ("suspended_at" IS NULL) AND ("ended_at" IS NULL)) OR (("membership_status" = 'suspended'::"text") AND ("activated_at" IS NOT NULL) AND ("suspended_at" IS NOT NULL) AND ("ended_at" IS NULL)) OR (("membership_status" = 'inactive'::"text") AND ("activated_at" IS NOT NULL) AND ("ended_at" IS NULL)) OR (("membership_status" = 'ended'::"text") AND ("ended_at" IS NOT NULL)))),
    CONSTRAINT "chk_organization_memberships_membership_key" CHECK ((("btrim"("membership_key") <> ''::"text") AND ("membership_key" = "upper"("membership_key")) AND ("membership_key" ~ '^MEM-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_organization_memberships_status" CHECK (("membership_status" = ANY (ARRAY['invited'::"text", 'active'::"text", 'suspended'::"text", 'inactive'::"text", 'ended'::"text"])))
);


ALTER TABLE "public"."organization_memberships" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."organizations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_name" "text" NOT NULL,
    "website_url" "text",
    "location_or_service_area" "text",
    "industry" "text",
    "business_stage" "text",
    "team_size" "text",
    "operating_model" "text",
    "public_presence_status" "text",
    "digital_ai_status" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."organizations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."payment_processor_configurations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "processor_key" "text" NOT NULL,
    "processor_display_name" "text" NOT NULL,
    "integration_type" "text" NOT NULL,
    "environment" "text" NOT NULL,
    "configuration_status" "text" DEFAULT 'awaiting_credentials'::"text" NOT NULL,
    "external_calls_enabled" boolean DEFAULT false NOT NULL,
    "hosted_payment_enabled" boolean DEFAULT false NOT NULL,
    "webhook_processing_enabled" boolean DEFAULT false NOT NULL,
    "merchant_identifier_secret_name" "text",
    "api_credential_secret_name" "text",
    "webhook_secret_name" "text",
    "hosted_payment_url" "text",
    "webhook_receiver_identifier" "text",
    "success_return_url" "text",
    "cancellation_return_url" "text",
    "failure_return_url" "text",
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "payment_processor_configurations_activation_guard" CHECK ((("configuration_status" <> 'active'::"text") OR (("external_calls_enabled" = true) AND ("hosted_payment_enabled" = true) AND ("merchant_identifier_secret_name" IS NOT NULL) AND ("api_credential_secret_name" IS NOT NULL) AND ("hosted_payment_url" IS NOT NULL)))),
    CONSTRAINT "payment_processor_configurations_environment_valid" CHECK (("environment" = ANY (ARRAY['test'::"text", 'production'::"text"]))),
    CONSTRAINT "payment_processor_configurations_integration_type_valid" CHECK (("integration_type" = ANY (ARRAY['hosted_payment'::"text", 'direct_api'::"text", 'hybrid'::"text"]))),
    CONSTRAINT "payment_processor_configurations_processor_key_valid" CHECK ((("processor_key" = "upper"("processor_key")) AND ("btrim"("processor_key") <> ''::"text"))),
    CONSTRAINT "payment_processor_configurations_status_valid" CHECK (("configuration_status" = ANY (ARRAY['awaiting_credentials'::"text", 'configured'::"text", 'testing'::"text", 'active'::"text", 'disabled'::"text"]))),
    CONSTRAINT "payment_processor_configurations_webhook_guard" CHECK ((("webhook_processing_enabled" = false) OR ("webhook_secret_name" IS NOT NULL)))
);


ALTER TABLE "public"."payment_processor_configurations" OWNER TO "postgres";


COMMENT ON TABLE "public"."payment_processor_configurations" IS 'Non-secret payment processor configuration. Sensitive processor credentials remain in Vault.';



COMMENT ON COLUMN "public"."payment_processor_configurations"."external_calls_enabled" IS 'Master database control. Must remain false until controlled sandbox integration testing is authorized.';



COMMENT ON COLUMN "public"."payment_processor_configurations"."merchant_identifier_secret_name" IS 'Vault secret name only. The merchant identifier value is not stored in this table.';



COMMENT ON COLUMN "public"."payment_processor_configurations"."api_credential_secret_name" IS 'Vault secret name only. The credential value is not stored in this table.';



COMMENT ON COLUMN "public"."payment_processor_configurations"."webhook_secret_name" IS 'Vault secret name only. The webhook secret value is not stored in this table.';



CREATE TABLE IF NOT EXISTS "public"."payment_transactions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "payment_key" "text" NOT NULL,
    "idempotency_key" "text" NOT NULL,
    "enrollment_id" "uuid" NOT NULL,
    "purchase_key" "text" NOT NULL,
    "organization_id" "uuid" NOT NULL,
    "processor_key" "text" NOT NULL,
    "transaction_type" "text" NOT NULL,
    "transaction_status" "text" DEFAULT 'created'::"text" NOT NULL,
    "amount" numeric(12,2) NOT NULL,
    "currency_code" "text" DEFAULT 'USD'::"text" NOT NULL,
    "processor_transaction_id" "text",
    "processor_event_id" "text",
    "processor_status" "text",
    "processor_response_code" "text",
    "processor_response_message" "text",
    "verified_at" timestamp with time zone,
    "failed_at" timestamp with time zone,
    "cancelled_at" timestamp with time zone,
    "refunded_at" timestamp with time zone,
    "processed_at" timestamp with time zone,
    "raw_request" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "raw_response" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "raw_callback" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "environment" "text" DEFAULT 'test'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_payment_transactions_amount" CHECK (("amount" > (0)::numeric)),
    CONSTRAINT "chk_payment_transactions_cancelled" CHECK ((("transaction_status" <> 'cancelled'::"text") OR ("cancelled_at" IS NOT NULL))),
    CONSTRAINT "chk_payment_transactions_currency" CHECK ((("currency_code" = "upper"("currency_code")) AND ("currency_code" ~ '^[A-Z]{3}$'::"text"))),
    CONSTRAINT "chk_payment_transactions_failed" CHECK ((("transaction_status" <> 'failed'::"text") OR ("failed_at" IS NOT NULL))),
    CONSTRAINT "chk_payment_transactions_idempotency_key" CHECK ((("btrim"("idempotency_key") <> ''::"text") AND ("idempotency_key" = "upper"("idempotency_key")) AND ("idempotency_key" ~ '^IDEM-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_payment_transactions_payment_key" CHECK ((("btrim"("payment_key") <> ''::"text") AND ("payment_key" = "upper"("payment_key")) AND ("payment_key" ~ '^PAY-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_payment_transactions_processor_key" CHECK ((("btrim"("processor_key") <> ''::"text") AND ("processor_key" = "upper"("processor_key")) AND ("processor_key" ~ '^[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_payment_transactions_refunded" CHECK ((("transaction_status" <> ALL (ARRAY['partially_refunded'::"text", 'refunded'::"text"])) OR ("refunded_at" IS NOT NULL))),
    CONSTRAINT "chk_payment_transactions_status" CHECK (("transaction_status" = ANY (ARRAY['created'::"text", 'pending'::"text", 'verified'::"text", 'failed'::"text", 'cancelled'::"text", 'partially_refunded'::"text", 'refunded'::"text"]))),
    CONSTRAINT "chk_payment_transactions_type" CHECK (("transaction_type" = ANY (ARRAY['sale'::"text", 'verification'::"text", 'refund'::"text", 'void'::"text"]))),
    CONSTRAINT "chk_payment_transactions_verified" CHECK ((("transaction_status" <> 'verified'::"text") OR ("verified_at" IS NOT NULL)))
);


ALTER TABLE "public"."payment_transactions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."pilot_log" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "pilot_id" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "submission_id" "text",
    "business_name" "text",
    "pilot_stage" "text",
    "pilot_status" "text",
    "operator" "text",
    "reviewer" "text",
    "next_action" "text",
    "blocker" "text",
    "notes" "text",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."pilot_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_approval_decisions" (
    "decision_key" "text" NOT NULL,
    "display_name" "text" NOT NULL,
    "target_approval_state_key" "text" NOT NULL,
    "description" "text",
    "requires_decision_notes" boolean DEFAULT false NOT NULL,
    "requires_decided_by" boolean DEFAULT true NOT NULL,
    "is_positive_decision" boolean DEFAULT false NOT NULL,
    "is_negative_decision" boolean DEFAULT false NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "sort_order" integer NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_approval_decisions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_approval_requests" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "approval_request_id" "text" NOT NULL,
    "source_table" "text" NOT NULL,
    "source_record_id" "text" NOT NULL,
    "source_record_label" "text",
    "approval_type" "text" NOT NULL,
    "approval_state_key" "text" NOT NULL,
    "requested_by" "text",
    "requested_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "assigned_to" "text",
    "decided_by" "text",
    "decided_at" timestamp with time zone,
    "decision_notes" "text",
    "decision_reason" "text",
    "environment" "text" DEFAULT 'test'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_approval_requests" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_approval_states" (
    "approval_state_key" "text" NOT NULL,
    "display_name" "text" NOT NULL,
    "state_group" "text" NOT NULL,
    "description" "text",
    "sort_order" integer NOT NULL,
    "is_terminal" boolean DEFAULT false NOT NULL,
    "is_approved" boolean DEFAULT false NOT NULL,
    "is_rejected" boolean DEFAULT false NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_approval_states" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_artifact_links" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "artifact_id" "uuid" NOT NULL,
    "execution_key" "text",
    "release_id" "text",
    "test_id" "text",
    "source_document_id" "uuid",
    "link_type" "text" NOT NULL,
    "link_reason" "text",
    "environment" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_artifact_links" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_artifact_versions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "artifact_id" "uuid" NOT NULL,
    "version_label" "text" NOT NULL,
    "version_status" "text" DEFAULT 'current'::"text" NOT NULL,
    "is_current" boolean DEFAULT true NOT NULL,
    "artifact_uri" "text",
    "checksum" "text",
    "release_id" "text",
    "created_by" "text",
    "environment" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_artifact_versions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_artifacts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "artifact_key" "text" NOT NULL,
    "artifact_name" "text" NOT NULL,
    "artifact_type" "text" NOT NULL,
    "artifact_status" "text" DEFAULT 'active'::"text" NOT NULL,
    "artifact_uri" "text",
    "storage_provider" "text",
    "version_label" "text",
    "checksum" "text",
    "environment" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_artifacts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_automation_actions" (
    "action_key" "text" NOT NULL,
    "display_name" "text" NOT NULL,
    "action_category" "text" NOT NULL,
    "description" "text",
    "target_layer" "text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "sort_order" integer DEFAULT 100 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "handler_type" "text",
    "handler_name" "text",
    "handler_configuration" "jsonb"
);


ALTER TABLE "public"."platform_automation_actions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_automation_events" (
    "event_key" "text" NOT NULL,
    "display_name" "text" NOT NULL,
    "event_category" "text" NOT NULL,
    "description" "text",
    "source_layer" "text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "sort_order" integer DEFAULT 100 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_automation_events" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_automation_executions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "execution_key" "text" NOT NULL,
    "event_key" "text" NOT NULL,
    "rule_key" "text" NOT NULL,
    "action_key" "text" NOT NULL,
    "source_table" "text",
    "source_record_id" "text",
    "source_record_label" "text",
    "execution_status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "idempotency_key" "text" NOT NULL,
    "execution_attempt" integer DEFAULT 1 NOT NULL,
    "started_at" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "failed_at" timestamp with time zone,
    "error_message" "text",
    "execution_notes" "text",
    "environment" "text" DEFAULT 'test'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "retry_policy_key" "text",
    "next_retry_at" timestamp with time zone,
    "retry_eligible" boolean DEFAULT false NOT NULL,
    "escalation_required" boolean DEFAULT false NOT NULL,
    "escalated_at" timestamp with time zone,
    "parent_execution_key" "text"
);


ALTER TABLE "public"."platform_automation_executions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_automation_invocations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "invocation_key" "text" NOT NULL,
    "execution_key" "text" NOT NULL,
    "work_queue_id" "text" NOT NULL,
    "action_key" "text" NOT NULL,
    "handler_type" "text" NOT NULL,
    "handler_name" "text" NOT NULL,
    "handler_configuration" "jsonb",
    "invocation_status" "text" DEFAULT 'prepared'::"text" NOT NULL,
    "invocation_attempt" integer DEFAULT 1 NOT NULL,
    "idempotency_key" "text" NOT NULL,
    "worker_name" "text" NOT NULL,
    "invoked_by" "text",
    "request_payload" "jsonb",
    "response_payload" "jsonb",
    "invocation_result" "text",
    "error_message" "text",
    "started_at" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "failed_at" timestamp with time zone,
    "environment" "text" DEFAULT 'test'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_platform_automation_invocations_status" CHECK (("invocation_status" = ANY (ARRAY['prepared'::"text", 'running'::"text", 'completed'::"text", 'failed'::"text"]))),
    CONSTRAINT "platform_automation_invocations_attempt_positive" CHECK (("invocation_attempt" > 0))
);


ALTER TABLE "public"."platform_automation_invocations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_automation_retry_policies" (
    "retry_policy_key" "text" NOT NULL,
    "display_name" "text" NOT NULL,
    "description" "text",
    "max_attempts" integer DEFAULT 3 NOT NULL,
    "retry_delay_minutes" integer DEFAULT 15 NOT NULL,
    "escalation_required_after_max_attempts" boolean DEFAULT true NOT NULL,
    "escalation_action_key" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "sort_order" integer DEFAULT 100 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_automation_retry_policies" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_automation_rules" (
    "rule_key" "text" NOT NULL,
    "event_key" "text" NOT NULL,
    "action_key" "text" NOT NULL,
    "execution_order" integer DEFAULT 100 NOT NULL,
    "rule_description" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "environment" "text" DEFAULT 'all'::"text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "retry_policy_key" "text",
    CONSTRAINT "platform_automation_rules_environment_check" CHECK (("environment" = ANY (ARRAY['test'::"text", 'qa'::"text", 'production'::"text", 'all'::"text"])))
);


ALTER TABLE "public"."platform_automation_rules" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_automation_work_queue" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "work_queue_id" "text" NOT NULL,
    "execution_key" "text" NOT NULL,
    "queue_status" "text" DEFAULT 'queued'::"text" NOT NULL,
    "scheduled_for" timestamp with time zone NOT NULL,
    "claimed_at" timestamp with time zone,
    "claimed_by" "text",
    "completed_at" timestamp with time zone,
    "failed_at" timestamp with time zone,
    "worker_name" "text",
    "execution_result" "text",
    "execution_notes" "text",
    "environment" "text" DEFAULT 'test'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_automation_work_queue" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_environments" (
    "environment_key" "text" NOT NULL,
    "display_name" "text" NOT NULL,
    "description" "text",
    "sort_order" integer NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_environments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_operator_actions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "operator_action_id" "text" NOT NULL,
    "approval_request_id" "text",
    "source_table" "text",
    "source_record_id" "text",
    "source_record_label" "text",
    "operator_action_type" "text" NOT NULL,
    "operator_action_status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "assigned_to" "text",
    "completed_by" "text",
    "completed_at" timestamp with time zone,
    "action_notes" "text",
    "action_result" "text",
    "environment" "text" DEFAULT 'test'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_platform_operator_actions_completion_fields" CHECK (((("operator_action_status" = 'pending'::"text") AND ("completed_by" IS NULL) AND ("completed_at" IS NULL)) OR (("operator_action_status" = 'completed'::"text") AND ("completed_by" IS NOT NULL) AND ("completed_at" IS NOT NULL)))),
    CONSTRAINT "chk_platform_operator_actions_status" CHECK (("operator_action_status" = ANY (ARRAY['pending'::"text", 'completed'::"text"])))
);


ALTER TABLE "public"."platform_operator_actions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_roles" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "role_key" "text" NOT NULL,
    "role_name" "text" NOT NULL,
    "role_description" "text",
    "role_scope" "text" NOT NULL,
    "organization_id" "uuid",
    "is_system_role" boolean DEFAULT false NOT NULL,
    "role_status" "text" DEFAULT 'active'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_platform_roles_role_key" CHECK ((("btrim"("role_key") <> ''::"text") AND ("role_key" = "lower"("role_key")) AND ("role_key" ~ '^[a-z0-9]+(?:_[a-z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_platform_roles_role_name" CHECK (("btrim"("role_name") <> ''::"text")),
    CONSTRAINT "chk_platform_roles_scope" CHECK (("role_scope" = ANY (ARRAY['platform'::"text", 'organization'::"text"]))),
    CONSTRAINT "chk_platform_roles_scope_organization" CHECK (((("role_scope" = 'platform'::"text") AND ("organization_id" IS NULL)) OR (("role_scope" = 'organization'::"text") AND ("organization_id" IS NOT NULL)))),
    CONSTRAINT "chk_platform_roles_status" CHECK (("role_status" = ANY (ARRAY['active'::"text", 'inactive'::"text", 'retired'::"text"]))),
    CONSTRAINT "chk_platform_roles_system_scope" CHECK ((("is_system_role" = false) OR ("role_scope" = 'platform'::"text")))
);


ALTER TABLE "public"."platform_roles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_user_profiles" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "user_id" "uuid" NOT NULL,
    "display_name" "text",
    "first_name" "text",
    "last_name" "text",
    "preferred_name" "text",
    "profile_status" "text" DEFAULT 'active'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_platform_user_profiles_display_name" CHECK ((("display_name" IS NULL) OR ("btrim"("display_name") <> ''::"text"))),
    CONSTRAINT "chk_platform_user_profiles_first_name" CHECK ((("first_name" IS NULL) OR ("btrim"("first_name") <> ''::"text"))),
    CONSTRAINT "chk_platform_user_profiles_last_name" CHECK ((("last_name" IS NULL) OR ("btrim"("last_name") <> ''::"text"))),
    CONSTRAINT "chk_platform_user_profiles_preferred_name" CHECK ((("preferred_name" IS NULL) OR ("btrim"("preferred_name") <> ''::"text"))),
    CONSTRAINT "chk_platform_user_profiles_status" CHECK (("profile_status" = ANY (ARRAY['active'::"text", 'inactive'::"text", 'suspended'::"text", 'deactivated'::"text"])))
);


ALTER TABLE "public"."platform_user_profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_workflow_states" (
    "state_key" "text" NOT NULL,
    "display_name" "text" NOT NULL,
    "state_group" "text" NOT NULL,
    "description" "text",
    "sort_order" integer NOT NULL,
    "is_terminal" boolean DEFAULT false NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_workflow_states" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_workflow_status_mappings" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "source_table" "text" NOT NULL,
    "source_column" "text" NOT NULL,
    "source_value" "text" NOT NULL,
    "normalized_state_key" "text" NOT NULL,
    "mapping_reason" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_workflow_status_mappings" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."platform_workflow_transitions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "from_state_key" "text" NOT NULL,
    "to_state_key" "text" NOT NULL,
    "transition_key" "text" NOT NULL,
    "transition_label" "text" NOT NULL,
    "description" "text",
    "requires_review" boolean DEFAULT false NOT NULL,
    "requires_approval" boolean DEFAULT false NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "sort_order" integer NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."platform_workflow_transitions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."program_enrollments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "enrollment_key" "text" NOT NULL,
    "purchase_key" "text" NOT NULL,
    "organization_id" "uuid" NOT NULL,
    "user_profile_id" "uuid" NOT NULL,
    "primary_contact_id" "uuid",
    "intake_submission_id" "text",
    "program_key" "text" NOT NULL,
    "program_name" "text" NOT NULL,
    "price_amount" numeric(12,2) NOT NULL,
    "currency_code" "text" DEFAULT 'USD'::"text" NOT NULL,
    "enrollment_status" "text" DEFAULT 'pending_payment'::"text" NOT NULL,
    "payment_status" "text" DEFAULT 'unpaid'::"text" NOT NULL,
    "intake_status" "text" DEFAULT 'not_started'::"text" NOT NULL,
    "deliverable_status" "text" DEFAULT 'not_started'::"text" NOT NULL,
    "current_step_key" "text",
    "next_step_key" "text",
    "progress_percent" numeric(5,2) DEFAULT 0 NOT NULL,
    "enrolled_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "activated_at" timestamp with time zone,
    "started_at" timestamp with time zone,
    "completed_at" timestamp with time zone,
    "cancelled_at" timestamp with time zone,
    "refunded_at" timestamp with time zone,
    "environment" "text" DEFAULT 'test'::"text" NOT NULL,
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "chk_program_enrollments_activation" CHECK (((("enrollment_status" = 'pending_payment'::"text") AND ("activated_at" IS NULL)) OR ("enrollment_status" = ANY (ARRAY['active'::"text", 'paused'::"text", 'completed'::"text", 'cancelled'::"text", 'refunded'::"text"])))),
    CONSTRAINT "chk_program_enrollments_active_payment" CHECK ((("enrollment_status" <> 'active'::"text") OR (("payment_status" = 'verified'::"text") AND ("activated_at" IS NOT NULL)))),
    CONSTRAINT "chk_program_enrollments_cancellation" CHECK ((("enrollment_status" <> 'cancelled'::"text") OR ("cancelled_at" IS NOT NULL))),
    CONSTRAINT "chk_program_enrollments_completion" CHECK ((("enrollment_status" <> 'completed'::"text") OR ("completed_at" IS NOT NULL))),
    CONSTRAINT "chk_program_enrollments_currency" CHECK ((("currency_code" = "upper"("currency_code")) AND ("currency_code" ~ '^[A-Z]{3}$'::"text"))),
    CONSTRAINT "chk_program_enrollments_deliverable_status" CHECK (("deliverable_status" = ANY (ARRAY['not_started'::"text", 'in_progress'::"text", 'pending_review'::"text", 'ready'::"text", 'delivered'::"text", 'replaced'::"text"]))),
    CONSTRAINT "chk_program_enrollments_enrollment_key" CHECK ((("btrim"("enrollment_key") <> ''::"text") AND ("enrollment_key" = "upper"("enrollment_key")) AND ("enrollment_key" ~ '^ENR-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_program_enrollments_intake_status" CHECK (("intake_status" = ANY (ARRAY['not_started'::"text", 'in_progress'::"text", 'submitted'::"text", 'under_review'::"text", 'changes_requested'::"text", 'approved'::"text"]))),
    CONSTRAINT "chk_program_enrollments_payment_status" CHECK (("payment_status" = ANY (ARRAY['unpaid'::"text", 'pending'::"text", 'verified'::"text", 'failed'::"text", 'partially_refunded'::"text", 'refunded'::"text"]))),
    CONSTRAINT "chk_program_enrollments_price" CHECK (("price_amount" >= (0)::numeric)),
    CONSTRAINT "chk_program_enrollments_program_key" CHECK ((("btrim"("program_key") <> ''::"text") AND ("program_key" = "upper"("program_key")) AND ("program_key" ~ '^[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_program_enrollments_program_name" CHECK (("btrim"("program_name") <> ''::"text")),
    CONSTRAINT "chk_program_enrollments_progress" CHECK ((("progress_percent" >= (0)::numeric) AND ("progress_percent" <= (100)::numeric))),
    CONSTRAINT "chk_program_enrollments_purchase_key" CHECK ((("btrim"("purchase_key") <> ''::"text") AND ("purchase_key" = "upper"("purchase_key")) AND ("purchase_key" ~ '^PUR-[A-Z0-9]+(?:-[A-Z0-9]+)*$'::"text"))),
    CONSTRAINT "chk_program_enrollments_refund" CHECK ((("enrollment_status" <> 'refunded'::"text") OR (("payment_status" = 'refunded'::"text") AND ("refunded_at" IS NOT NULL)))),
    CONSTRAINT "chk_program_enrollments_status" CHECK (("enrollment_status" = ANY (ARRAY['pending_payment'::"text", 'active'::"text", 'paused'::"text", 'completed'::"text", 'cancelled'::"text", 'refunded'::"text"])))
);


ALTER TABLE "public"."program_enrollments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."qa_test_log" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "test_id" "text",
    "run_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "test_name" "text",
    "page_source" "text",
    "submission_id" "text",
    "expected_result" "text",
    "actual_result" "text",
    "status" "text",
    "notes" "text",
    "environment" "text"
);


ALTER TABLE "public"."qa_test_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."readiness_snapshots" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "snapshot_id" "text" NOT NULL,
    "submission_id" "text",
    "packet_id" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "business_name" "text",
    "contact_name" "text",
    "email" "text",
    "primary_collection_path" "text",
    "readiness_outcome" "text",
    "tubs_eligibility_status" "text",
    "snapshot_title" "text",
    "plain_english_summary" "text",
    "strengths" "text",
    "watch_items" "text",
    "recommended_next_step" "text",
    "human_review_status" "text",
    "paid_support_candidate" boolean DEFAULT false NOT NULL,
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."readiness_snapshots" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."reference_import_batches" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "batch_id" "text" NOT NULL,
    "batch_name" "text" NOT NULL,
    "source_title" "text",
    "source_url" "text",
    "source_type" "text",
    "source_authority" "text",
    "approval_status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "target_tables" "text",
    "row_count_expected" integer,
    "row_count_loaded" integer,
    "verification_status" "text" DEFAULT 'Pending'::"text" NOT NULL,
    "loaded_by" "text",
    "loaded_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."reference_import_batches" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."release_log" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "release_id" "text" NOT NULL,
    "release_date" "date",
    "version" "text",
    "type" "text",
    "summary" "text",
    "status" "text",
    "source_doc" "text",
    "implemented_by" "text",
    "qa_status" "text",
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."release_log" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."review_queue" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "review_id" "text" NOT NULL,
    "submission_id" "text",
    "packet_id" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "review_type" "text",
    "priority" "text",
    "reason" "text",
    "owner_or_reviewer" "text",
    "status" "text" DEFAULT 'Open'::"text" NOT NULL,
    "due_date" "date",
    "decision" "text",
    "decision_date" timestamp with time zone,
    "notes" "text",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."review_queue" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."rubric_dimensions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "rubric_id" "uuid" NOT NULL,
    "dimension_key" "text" NOT NULL,
    "label" "text" NOT NULL,
    "description" "text",
    "scale_min" integer DEFAULT 1 NOT NULL,
    "scale_max" integer DEFAULT 5 NOT NULL,
    "weight" numeric(6,3) DEFAULT 1.000 NOT NULL,
    "low_definition" "text",
    "medium_definition" "text",
    "high_definition" "text",
    "sort_order" integer DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."rubric_dimensions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."rubric_scores" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "rubric_id" "uuid" NOT NULL,
    "dimension_id" "uuid",
    "submission_id" "text",
    "packet_id" "text",
    "organization_id" "uuid",
    "score" numeric(5,2),
    "rationale" "text",
    "evidence" "text",
    "scored_by" "text",
    "scored_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."rubric_scores" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."rubrics" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "rubric_key" "text" NOT NULL,
    "name" "text" NOT NULL,
    "purpose" "text",
    "version" "text" DEFAULT 'v0.1'::"text" NOT NULL,
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."rubrics" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."services" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "organization_id" "uuid",
    "service_name" "text" NOT NULL,
    "description" "text",
    "pricing_note" "text",
    "customer_type" "text",
    "delivery_notes" "text",
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."services" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."source_documents" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "organization_id" "uuid",
    "source_type" "text",
    "title" "text" NOT NULL,
    "url" "text",
    "file_ref" "text",
    "source_text" "text",
    "status" "text" DEFAULT 'Active'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."source_documents" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tub_entry_packets" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "packet_id" "text" NOT NULL,
    "submission_id" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "business_name" "text",
    "contact_name" "text",
    "primary_collection_path" "text",
    "readiness_outcome" "text",
    "business_basics" "text",
    "owner_concern" "text",
    "operating_model_context" "text",
    "public_presence_context" "text",
    "digital_ai_context" "text",
    "professional_support_context" "text",
    "governance_notes" "text",
    "missing_context_log" "text",
    "carry_forward_summary" "text",
    "packet_status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "reviewer_notes" "text",
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "environment" "text"
);


ALTER TABLE "public"."tub_entry_packets" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tub_questions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "section_id" "uuid" NOT NULL,
    "question_key" "text" NOT NULL,
    "question_text" "text" NOT NULL,
    "question_purpose" "text",
    "field_mapping" "text",
    "required_for_start" boolean DEFAULT false NOT NULL,
    "review_weight" integer DEFAULT 0 NOT NULL,
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."tub_questions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tub_sections" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "template_version_id" "uuid" NOT NULL,
    "section_key" "text" NOT NULL,
    "section_name" "text" NOT NULL,
    "section_purpose" "text",
    "sequence_number" integer DEFAULT 0 NOT NULL,
    "output_type" "text",
    "review_required" boolean DEFAULT true NOT NULL,
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."tub_sections" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tub_template_versions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "template_id" "uuid" NOT NULL,
    "version_label" "text" NOT NULL,
    "version_status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "diagnostic_rule" "text",
    "output_rule" "text",
    "coreflow_boundary_rule" "text",
    "source_summary" "text",
    "created_by" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."tub_template_versions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."tub_templates" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "template_key" "text" NOT NULL,
    "template_name" "text" NOT NULL,
    "purpose" "text",
    "owner" "text",
    "status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "approval_status" "text" DEFAULT 'Draft'::"text" NOT NULL,
    "source_document_id" "uuid",
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."tub_templates" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_organization_membership_lookup" WITH ("security_invoker"='true') AS
 SELECT "m"."id" AS "organization_membership_id",
    "m"."membership_key",
    "m"."organization_id",
    "o"."business_name" AS "organization_name",
    "m"."user_profile_id",
    "p"."user_id",
    "p"."display_name",
    "p"."first_name",
    "p"."last_name",
    "p"."preferred_name",
    "p"."profile_status",
    "m"."role_id",
    "r"."role_key",
    "r"."role_name",
    "r"."role_description",
    "r"."role_scope",
    "r"."is_system_role",
    "r"."role_status",
    "m"."membership_status",
    "m"."invited_at",
    "m"."activated_at",
    "m"."suspended_at",
    "m"."ended_at",
    "m"."created_at",
    "m"."updated_at"
   FROM ((("public"."organization_memberships" "m"
     JOIN "public"."organizations" "o" ON (("o"."id" = "m"."organization_id")))
     JOIN "public"."platform_user_profiles" "p" ON (("p"."id" = "m"."user_profile_id")))
     JOIN "public"."platform_roles" "r" ON (("r"."id" = "m"."role_id")));


ALTER VIEW "public"."v_organization_membership_lookup" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_payment_operations_exceptions" AS
 WITH "controlled_test_records" AS (
         SELECT "unnest"(ARRAY['EXEC-B20-RETRY-ELIGIBLE-001'::"text", 'EXEC-B23-FAILURE-001'::"text", 'INV-B23-FAILURE-001'::"text"]) AS "reference_key"
        ), "payment_exceptions" AS (
         SELECT 'CRITICAL'::"text" AS "severity",
            'ACTIVE_ENROLLMENT_WITHOUT_VERIFIED_PAYMENT'::"text" AS "exception_type",
            "e"."enrollment_key" AS "reference_key",
            "e"."organization_id",
            "e"."created_at" AS "detected_from",
            "concat"('Enrollment is active but no verified payment exists. ', 'Enrollment payment status: ', "e"."payment_status", '.') AS "details"
           FROM "public"."program_enrollments" "e"
          WHERE (("e"."enrollment_status" = 'active'::"text") AND (("e"."payment_status" <> 'verified'::"text") OR ("e"."activated_at" IS NULL) OR (NOT (EXISTS ( SELECT 1
                   FROM "public"."payment_transactions" "p"
                  WHERE (("p"."enrollment_id" = "e"."id") AND ("p"."transaction_status" = 'verified'::"text") AND ("p"."verified_at" IS NOT NULL)))))))
        UNION ALL
         SELECT 'CRITICAL'::"text",
            'VERIFIED_PAYMENT_WITHOUT_ACTIVE_ENROLLMENT'::"text",
            "p"."payment_key",
            "p"."organization_id",
            "p"."verified_at",
            "concat"('Payment is verified but enrollment is not fully active. ', 'Enrollment: ', "e"."enrollment_key", '; enrollment status: ', "e"."enrollment_status", '; enrollment payment status: ', "e"."payment_status", '.') AS "concat"
           FROM ("public"."payment_transactions" "p"
             JOIN "public"."program_enrollments" "e" ON (("e"."id" = "p"."enrollment_id")))
          WHERE (("p"."transaction_status" = 'verified'::"text") AND (("e"."enrollment_status" <> 'active'::"text") OR ("e"."payment_status" <> 'verified'::"text") OR ("e"."activated_at" IS NULL)))
        UNION ALL
         SELECT 'HIGH'::"text",
            'VERIFIED_PAYMENT_MISSING_PROCESSOR_EVIDENCE'::"text",
            "p"."payment_key",
            "p"."organization_id",
            COALESCE("p"."verified_at", "p"."created_at") AS "coalesce",
            "concat"('Verified payment is missing required processor evidence. ', 'Response code: ', COALESCE("p"."processor_response_code", 'NULL'::"text"), '; processor transaction ID present: ',
                CASE
                    WHEN ("p"."processor_transaction_id" IS NULL) THEN 'no'::"text"
                    ELSE 'yes'::"text"
                END, '; processor event ID present: ',
                CASE
                    WHEN ("p"."processor_event_id" IS NULL) THEN 'no'::"text"
                    ELSE 'yes'::"text"
                END, '.') AS "concat"
           FROM "public"."payment_transactions" "p"
          WHERE (("p"."transaction_status" = 'verified'::"text") AND (("p"."processor_transaction_id" IS NULL) OR ("p"."processor_event_id" IS NULL) OR ("p"."processor_status" IS NULL) OR ("p"."processor_response_code" IS NULL) OR ("p"."verified_at" IS NULL) OR ("p"."processed_at" IS NULL)))
        UNION ALL
         SELECT 'HIGH'::"text",
            'FAILED_PAYMENT_MISSING_FAILURE_EVIDENCE'::"text",
            "p"."payment_key",
            "p"."organization_id",
            COALESCE("p"."failed_at", "p"."created_at") AS "coalesce",
            "concat"('Failed payment lacks complete failure evidence. ', 'Response code: ', COALESCE("p"."processor_response_code", 'NULL'::"text"), '; failed_at present: ',
                CASE
                    WHEN ("p"."failed_at" IS NULL) THEN 'no'::"text"
                    ELSE 'yes'::"text"
                END, '; processed_at present: ',
                CASE
                    WHEN ("p"."processed_at" IS NULL) THEN 'no'::"text"
                    ELSE 'yes'::"text"
                END, '.') AS "concat"
           FROM "public"."payment_transactions" "p"
          WHERE (("p"."transaction_status" = 'failed'::"text") AND (("p"."failed_at" IS NULL) OR ("p"."processed_at" IS NULL) OR ("p"."processor_transaction_id" IS NULL) OR ("p"."processor_event_id" IS NULL)))
        UNION ALL
         SELECT 'MEDIUM'::"text",
            'STALE_PAYMENT_ATTEMPT'::"text",
            "p"."payment_key",
            "p"."organization_id",
            "p"."created_at",
            "concat"('Payment has remained ', "p"."transaction_status", ' for ', ("floor"((EXTRACT(epoch FROM ("now"() - "p"."created_at")) / (60)::numeric)))::"text", ' minutes. Enrollment: ', "e"."enrollment_key", '.') AS "concat"
           FROM ("public"."payment_transactions" "p"
             JOIN "public"."program_enrollments" "e" ON (("e"."id" = "p"."enrollment_id")))
          WHERE (("p"."transaction_status" = ANY (ARRAY['created'::"text", 'pending'::"text"])) AND ("p"."created_at" < ("now"() - '00:15:00'::interval)))
        ), "automation_exceptions" AS (
         SELECT
                CASE
                    WHEN "e"."escalation_required" THEN 'HIGH'::"text"
                    ELSE 'MEDIUM'::"text"
                END AS "severity",
            'FAILED_AUTOMATION_EXECUTION'::"text" AS "exception_type",
            "e"."execution_key" AS "reference_key",
            NULL::"uuid" AS "organization_id",
            COALESCE("e"."failed_at", "e"."updated_at", "e"."created_at") AS "detected_from",
            "concat"('Automation execution failed. Action: ', "e"."action_key", '; attempt: ', ("e"."execution_attempt")::"text", '; retry eligible: ', ("e"."retry_eligible")::"text", '; next retry: ', COALESCE(("e"."next_retry_at")::"text", 'none'::"text"), '; escalation required: ', ("e"."escalation_required")::"text", '; error: ', COALESCE("e"."error_message", 'not supplied'::"text"), '.') AS "details"
           FROM "public"."platform_automation_executions" "e"
          WHERE (("e"."execution_status" = 'failed'::"text") AND (NOT (EXISTS ( SELECT 1
                   FROM "controlled_test_records" "c"
                  WHERE ("c"."reference_key" = "e"."execution_key")))) AND (("e"."escalation_required" = true) OR ("e"."retry_eligible" = false) OR ("e"."next_retry_at" IS NULL) OR ("e"."next_retry_at" < ("now"() - '00:15:00'::interval))))
        UNION ALL
         SELECT 'HIGH'::"text",
            'FAILED_AUTOMATION_INVOCATION'::"text",
            "i"."invocation_key",
            NULL::"uuid" AS "uuid",
            COALESCE("i"."failed_at", "i"."updated_at", "i"."created_at") AS "coalesce",
            "concat"('Automation invocation failed. Execution: ', "i"."execution_key", '; handler: ', "i"."handler_name", '; worker: ', "i"."worker_name", '; attempt: ', ("i"."invocation_attempt")::"text", '; error: ', COALESCE("i"."error_message", 'not supplied'::"text"), '.') AS "concat"
           FROM "public"."platform_automation_invocations" "i"
          WHERE (("i"."invocation_status" = 'failed'::"text") AND (NOT (EXISTS ( SELECT 1
                   FROM "controlled_test_records" "c"
                  WHERE ("c"."reference_key" = "i"."invocation_key")))))
        UNION ALL
         SELECT 'MEDIUM'::"text",
            'STALE_AUTOMATION_WORK_QUEUE_ITEM'::"text",
            "q"."work_queue_id",
            NULL::"uuid" AS "uuid",
            "q"."created_at",
            "concat"('Work queue item remains ', "q"."queue_status", '. Scheduled for: ', ("q"."scheduled_for")::"text", '; claimed by: ', COALESCE("q"."claimed_by", 'nobody'::"text"), '; execution: ', "q"."execution_key", '.') AS "concat"
           FROM "public"."platform_automation_work_queue" "q"
          WHERE ((("q"."queue_status" = 'queued'::"text") AND ("q"."scheduled_for" < ("now"() - '00:15:00'::interval))) OR (("q"."queue_status" = 'claimed'::"text") AND ("q"."claimed_at" < ("now"() - '00:30:00'::interval)) AND ("q"."completed_at" IS NULL) AND ("q"."failed_at" IS NULL)))
        )
 SELECT "severity",
    "exception_type",
    "reference_key",
    "organization_id",
    "detected_from",
    "details"
   FROM ( SELECT "payment_exceptions"."severity",
            "payment_exceptions"."exception_type",
            "payment_exceptions"."reference_key",
            "payment_exceptions"."organization_id",
            "payment_exceptions"."detected_from",
            "payment_exceptions"."details"
           FROM "payment_exceptions"
        UNION ALL
         SELECT "automation_exceptions"."severity",
            "automation_exceptions"."exception_type",
            "automation_exceptions"."reference_key",
            "automation_exceptions"."organization_id",
            "automation_exceptions"."detected_from",
            "automation_exceptions"."details"
           FROM "automation_exceptions") "exceptions";


ALTER VIEW "public"."v_payment_operations_exceptions" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_platform_approval_decision_lookup" WITH ("security_invoker"='true') AS
 SELECT "pad"."decision_key",
    "pad"."display_name" AS "decision_name",
    "pad"."target_approval_state_key",
    "pas"."display_name" AS "target_approval_state_name",
    "pas"."state_group" AS "target_approval_state_group",
    "pas"."is_terminal" AS "target_is_terminal",
    "pas"."is_approved" AS "target_is_approved",
    "pas"."is_rejected" AS "target_is_rejected",
    "pad"."requires_decision_notes",
    "pad"."requires_decided_by",
    "pad"."is_positive_decision",
    "pad"."is_negative_decision",
    "pad"."is_active",
    "pad"."sort_order",
    "pad"."description"
   FROM ("public"."platform_approval_decisions" "pad"
     JOIN "public"."platform_approval_states" "pas" ON (("pas"."approval_state_key" = "pad"."target_approval_state_key")))
  WHERE (("pad"."is_active" = true) AND ("pas"."is_active" = true))
  ORDER BY "pad"."sort_order";


ALTER VIEW "public"."v_platform_approval_decision_lookup" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_platform_approval_request_lookup" WITH ("security_invoker"='true') AS
 SELECT "par"."approval_request_id",
    "par"."source_table",
    "par"."source_record_id",
    "par"."source_record_label",
    "par"."approval_type",
    "par"."approval_state_key",
    "pas"."display_name" AS "approval_state_name",
    "pas"."state_group" AS "approval_state_group",
    "pas"."is_terminal",
    "pas"."is_approved",
    "pas"."is_rejected",
    "par"."requested_by",
    "par"."requested_at",
    "par"."assigned_to",
    "par"."decided_by",
    "par"."decided_at",
    "par"."decision_notes",
    "par"."decision_reason",
    "par"."environment",
    "par"."created_at",
    "par"."updated_at"
   FROM ("public"."platform_approval_requests" "par"
     JOIN "public"."platform_approval_states" "pas" ON (("pas"."approval_state_key" = "par"."approval_state_key")))
  WHERE ("pas"."is_active" = true)
  ORDER BY "par"."created_at", "par"."approval_request_id";


ALTER VIEW "public"."v_platform_approval_request_lookup" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_platform_artifact_lookup" AS
 SELECT "pa"."artifact_key",
    "pa"."artifact_name",
    "pa"."artifact_type",
    "pa"."artifact_status",
    "pav"."version_label" AS "current_version_label",
    "pav"."version_status" AS "current_version_status",
    "pav"."release_id" AS "current_version_release_id",
    "count"(DISTINCT "pal"."execution_key") AS "linked_execution_count",
    "count"(DISTINCT "pal"."release_id") AS "linked_release_count",
    "count"(DISTINCT "pal"."test_id") AS "linked_qa_count",
    "count"(DISTINCT "pal"."source_document_id") AS "linked_source_count",
    "max"("pal"."test_id") AS "latest_qa_test_id",
    "pa"."environment",
    "pa"."created_at",
    "pa"."updated_at"
   FROM (("public"."platform_artifacts" "pa"
     LEFT JOIN "public"."platform_artifact_versions" "pav" ON ((("pav"."artifact_id" = "pa"."id") AND ("pav"."is_current" = true))))
     LEFT JOIN "public"."platform_artifact_links" "pal" ON (("pal"."artifact_id" = "pa"."id")))
  GROUP BY "pa"."id", "pa"."artifact_key", "pa"."artifact_name", "pa"."artifact_type", "pa"."artifact_status", "pav"."version_label", "pav"."version_status", "pav"."release_id", "pa"."environment", "pa"."created_at", "pa"."updated_at";


ALTER VIEW "public"."v_platform_artifact_lookup" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_platform_automation_invocation_operations" WITH ("security_invoker"='true') AS
 SELECT "i"."invocation_key",
    "i"."invocation_status",
    "i"."invocation_attempt",
    "i"."idempotency_key" AS "invocation_idempotency_key",
    "i"."handler_type",
    "i"."handler_name",
    "i"."handler_configuration",
    "i"."worker_name" AS "invocation_worker_name",
    "i"."invoked_by",
    "i"."request_payload",
    "i"."response_payload",
    "i"."invocation_result",
    "i"."error_message" AS "invocation_error_message",
    "i"."started_at" AS "invocation_started_at",
    "i"."completed_at" AS "invocation_completed_at",
    "i"."failed_at" AS "invocation_failed_at",
    "i"."created_at" AS "invocation_created_at",
    "i"."updated_at" AS "invocation_updated_at",
    "e"."execution_key",
    "e"."parent_execution_key",
    "e"."execution_attempt",
    "e"."execution_status",
    "e"."idempotency_key" AS "execution_idempotency_key",
    "e"."retry_policy_key",
    "e"."retry_eligible",
    "e"."next_retry_at",
    "e"."escalation_required",
    "e"."environment",
    "e"."event_key",
    "e"."rule_key",
    "e"."action_key",
    "e"."source_table",
    "e"."source_record_id",
    "e"."source_record_label",
    "e"."started_at" AS "execution_started_at",
    "e"."completed_at" AS "execution_completed_at",
    "e"."failed_at" AS "execution_failed_at",
    "e"."error_message" AS "execution_error_message",
    "q"."work_queue_id",
    "q"."queue_status",
    "q"."scheduled_for",
    "q"."claimed_at",
    "q"."claimed_by",
    "q"."worker_name" AS "queue_worker_name",
    "q"."completed_at" AS "queue_completed_at",
    "q"."failed_at" AS "queue_failed_at",
    "q"."execution_result",
        CASE
            WHEN (("i"."invocation_status" = 'prepared'::"text") AND ("i"."started_at" IS NULL) AND ("i"."completed_at" IS NULL) AND ("i"."failed_at" IS NULL)) THEN true
            WHEN (("i"."invocation_status" = 'running'::"text") AND ("i"."started_at" IS NOT NULL) AND ("i"."completed_at" IS NULL) AND ("i"."failed_at" IS NULL)) THEN true
            WHEN (("i"."invocation_status" = 'completed'::"text") AND ("i"."started_at" IS NOT NULL) AND ("i"."completed_at" IS NOT NULL) AND ("i"."failed_at" IS NULL) AND ("i"."invocation_result" IS NOT NULL)) THEN true
            WHEN (("i"."invocation_status" = 'failed'::"text") AND ("i"."started_at" IS NOT NULL) AND ("i"."failed_at" IS NOT NULL) AND ("i"."completed_at" IS NULL) AND ("i"."error_message" IS NOT NULL)) THEN true
            ELSE false
        END AS "invocation_lifecycle_is_valid",
        CASE
            WHEN ("i"."invocation_status" = 'completed'::"text") THEN (("e"."execution_status" = 'completed'::"text") AND ("q"."queue_status" = 'completed'::"text"))
            WHEN ("i"."invocation_status" = 'failed'::"text") THEN (("e"."execution_status" = 'failed'::"text") AND ("q"."queue_status" = 'failed'::"text"))
            ELSE true
        END AS "terminal_state_is_aligned",
        CASE
            WHEN (("i"."worker_name" IS NULL) OR ("q"."worker_name" IS NULL)) THEN true
            ELSE ("i"."worker_name" = "q"."worker_name")
        END AS "worker_is_aligned",
    (("i"."environment" = "e"."environment") AND ("e"."environment" = "q"."environment")) AS "environment_is_aligned"
   FROM (("public"."platform_automation_invocations" "i"
     JOIN "public"."platform_automation_executions" "e" ON (("e"."execution_key" = "i"."execution_key")))
     JOIN "public"."platform_automation_work_queue" "q" ON ((("q"."work_queue_id" = "i"."work_queue_id") AND ("q"."execution_key" = "i"."execution_key"))));


ALTER VIEW "public"."v_platform_automation_invocation_operations" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_platform_operator_action_lookup" WITH ("security_invoker"='true') AS
 SELECT "poa"."operator_action_id",
    "poa"."approval_request_id",
    "par"."approval_type",
    "par"."approval_state_key",
    "pas"."display_name" AS "approval_state_name",
    "pas"."state_group" AS "approval_state_group",
    "pas"."is_terminal" AS "approval_is_terminal",
    "pas"."is_approved" AS "approval_is_approved",
    "pas"."is_rejected" AS "approval_is_rejected",
    "par"."decision_reason",
    "par"."decided_by",
    "par"."decided_at",
    "poa"."source_table",
    "poa"."source_record_id",
    "poa"."source_record_label",
    "poa"."operator_action_type",
    "poa"."operator_action_status",
    "poa"."assigned_to",
    "poa"."completed_by",
    "poa"."completed_at",
    "poa"."action_notes",
    "poa"."action_result",
    "poa"."environment",
    "poa"."created_at",
    "poa"."updated_at"
   FROM (("public"."platform_operator_actions" "poa"
     LEFT JOIN "public"."platform_approval_requests" "par" ON (("par"."approval_request_id" = "poa"."approval_request_id")))
     LEFT JOIN "public"."platform_approval_states" "pas" ON (("pas"."approval_state_key" = "par"."approval_state_key")))
  ORDER BY "poa"."created_at", "poa"."operator_action_id";


ALTER VIEW "public"."v_platform_operator_action_lookup" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_platform_user_profile_lookup" WITH ("security_invoker"='true') AS
 SELECT "id" AS "user_profile_id",
    "user_id",
    "display_name",
    "first_name",
    "last_name",
    "preferred_name",
    "profile_status",
    "created_at",
    "updated_at"
   FROM "public"."platform_user_profiles" "p";


ALTER VIEW "public"."v_platform_user_profile_lookup" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_platform_workflow_status_normalized" WITH ("security_invoker"='true') AS
 WITH "live_status_values" AS (
         SELECT 'action_queue'::"text" AS "source_table",
            'status'::"text" AS "source_column",
            "action_queue"."status" AS "source_value",
            "count"(*) AS "record_count"
           FROM "public"."action_queue"
          WHERE ("action_queue"."status" IS NOT NULL)
          GROUP BY "action_queue"."status"
        UNION ALL
         SELECT 'review_queue'::"text",
            'status'::"text",
            "review_queue"."status",
            "count"(*) AS "count"
           FROM "public"."review_queue"
          WHERE ("review_queue"."status" IS NOT NULL)
          GROUP BY "review_queue"."status"
        UNION ALL
         SELECT 'tub_entry_packets'::"text",
            'packet_status'::"text",
            "tub_entry_packets"."packet_status",
            "count"(*) AS "count"
           FROM "public"."tub_entry_packets"
          WHERE ("tub_entry_packets"."packet_status" IS NOT NULL)
          GROUP BY "tub_entry_packets"."packet_status"
        UNION ALL
         SELECT 'coreflow_handoffs'::"text",
            'coreflow_record_status'::"text",
            "coreflow_handoffs"."coreflow_record_status",
            "count"(*) AS "count"
           FROM "public"."coreflow_handoffs"
          WHERE ("coreflow_handoffs"."coreflow_record_status" IS NOT NULL)
          GROUP BY "coreflow_handoffs"."coreflow_record_status"
        UNION ALL
         SELECT 'coreflow_handoffs'::"text",
            'task_status'::"text",
            "coreflow_handoffs"."task_status",
            "count"(*) AS "count"
           FROM "public"."coreflow_handoffs"
          WHERE ("coreflow_handoffs"."task_status" IS NOT NULL)
          GROUP BY "coreflow_handoffs"."task_status"
        UNION ALL
         SELECT 'coreflow_handoffs'::"text",
            'report_queue_status'::"text",
            "coreflow_handoffs"."report_queue_status",
            "count"(*) AS "count"
           FROM "public"."coreflow_handoffs"
          WHERE ("coreflow_handoffs"."report_queue_status" IS NOT NULL)
          GROUP BY "coreflow_handoffs"."report_queue_status"
        UNION ALL
         SELECT 'coreflow_handoffs'::"text",
            'follow_up_status'::"text",
            "coreflow_handoffs"."follow_up_status",
            "count"(*) AS "count"
           FROM "public"."coreflow_handoffs"
          WHERE ("coreflow_handoffs"."follow_up_status" IS NOT NULL)
          GROUP BY "coreflow_handoffs"."follow_up_status"
        UNION ALL
         SELECT 'coreflow_handoffs'::"text",
            'dashboard_status'::"text",
            "coreflow_handoffs"."dashboard_status",
            "count"(*) AS "count"
           FROM "public"."coreflow_handoffs"
          WHERE ("coreflow_handoffs"."dashboard_status" IS NOT NULL)
          GROUP BY "coreflow_handoffs"."dashboard_status"
        UNION ALL
         SELECT 'intake_submissions'::"text",
            'routing_status'::"text",
            "intake_submissions"."routing_status",
            "count"(*) AS "count"
           FROM "public"."intake_submissions"
          WHERE ("intake_submissions"."routing_status" IS NOT NULL)
          GROUP BY "intake_submissions"."routing_status"
        UNION ALL
         SELECT 'diagnostic_routing'::"text",
            'status'::"text",
            "diagnostic_routing"."status",
            "count"(*) AS "count"
           FROM "public"."diagnostic_routing"
          WHERE ("diagnostic_routing"."status" IS NOT NULL)
          GROUP BY "diagnostic_routing"."status"
        UNION ALL
         SELECT 'diagnostic_routing'::"text",
            'readiness_outcome'::"text",
            "diagnostic_routing"."readiness_outcome",
            "count"(*) AS "count"
           FROM "public"."diagnostic_routing"
          WHERE ("diagnostic_routing"."readiness_outcome" IS NOT NULL)
          GROUP BY "diagnostic_routing"."readiness_outcome"
        UNION ALL
         SELECT 'diagnostic_routing'::"text",
            'tubs_eligibility_status'::"text",
            "diagnostic_routing"."tubs_eligibility_status",
            "count"(*) AS "count"
           FROM "public"."diagnostic_routing"
          WHERE ("diagnostic_routing"."tubs_eligibility_status" IS NOT NULL)
          GROUP BY "diagnostic_routing"."tubs_eligibility_status"
        UNION ALL
         SELECT 'diagnostic_routing'::"text",
            'collection_path_status'::"text",
            "diagnostic_routing"."collection_path_status",
            "count"(*) AS "count"
           FROM "public"."diagnostic_routing"
          WHERE ("diagnostic_routing"."collection_path_status" IS NOT NULL)
          GROUP BY "diagnostic_routing"."collection_path_status"
        UNION ALL
         SELECT 'readiness_snapshots'::"text",
            'status'::"text",
            "readiness_snapshots"."status",
            "count"(*) AS "count"
           FROM "public"."readiness_snapshots"
          WHERE ("readiness_snapshots"."status" IS NOT NULL)
          GROUP BY "readiness_snapshots"."status"
        UNION ALL
         SELECT 'readiness_snapshots'::"text",
            'human_review_status'::"text",
            "readiness_snapshots"."human_review_status",
            "count"(*) AS "count"
           FROM "public"."readiness_snapshots"
          WHERE ("readiness_snapshots"."human_review_status" IS NOT NULL)
          GROUP BY "readiness_snapshots"."human_review_status"
        )
 SELECT "l"."source_table",
    "l"."source_column",
    "l"."source_value",
    "m"."normalized_state_key",
    "s"."display_name" AS "normalized_display_name",
    "s"."state_group",
    "s"."is_terminal",
    "l"."record_count"
   FROM (("live_status_values" "l"
     LEFT JOIN "public"."platform_workflow_status_mappings" "m" ON ((("m"."source_table" = "l"."source_table") AND ("m"."source_column" = "l"."source_column") AND ("m"."source_value" = "l"."source_value") AND ("m"."is_active" = true))))
     LEFT JOIN "public"."platform_workflow_states" "s" ON (("s"."state_key" = "m"."normalized_state_key")))
  ORDER BY "l"."source_table", "l"."source_column", "l"."source_value";


ALTER VIEW "public"."v_platform_workflow_status_normalized" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."v_platform_workflow_transition_lookup" WITH ("security_invoker"='true') AS
 SELECT "t"."transition_key",
    "t"."transition_label",
    "t"."from_state_key",
    "fs"."display_name" AS "from_display_name",
    "fs"."state_group" AS "from_state_group",
    "fs"."is_terminal" AS "from_is_terminal",
    "t"."to_state_key",
    "ts"."display_name" AS "to_display_name",
    "ts"."state_group" AS "to_state_group",
    "ts"."is_terminal" AS "to_is_terminal",
    "t"."requires_review",
    "t"."requires_approval",
    "t"."is_active",
    "t"."sort_order",
    "t"."description"
   FROM (("public"."platform_workflow_transitions" "t"
     JOIN "public"."platform_workflow_states" "fs" ON (("fs"."state_key" = "t"."from_state_key")))
     JOIN "public"."platform_workflow_states" "ts" ON (("ts"."state_key" = "t"."to_state_key")))
  WHERE ("t"."is_active" = true)
  ORDER BY "t"."sort_order";


ALTER VIEW "public"."v_platform_workflow_transition_lookup" OWNER TO "postgres";


ALTER TABLE ONLY "public"."acceptance_matrix"
    ADD CONSTRAINT "acceptance_matrix_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."acceptance_matrix"
    ADD CONSTRAINT "acceptance_matrix_test_id_key" UNIQUE ("test_id");



ALTER TABLE ONLY "public"."action_queue"
    ADD CONSTRAINT "action_queue_action_id_key" UNIQUE ("action_id");



ALTER TABLE ONLY "public"."action_queue"
    ADD CONSTRAINT "action_queue_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."audit_log"
    ADD CONSTRAINT "audit_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."checkout_policy_acceptances"
    ADD CONSTRAINT "checkout_policy_acceptances_acceptance_key_key" UNIQUE ("acceptance_key");



ALTER TABLE ONLY "public"."checkout_policy_acceptances"
    ADD CONSTRAINT "checkout_policy_acceptances_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."collection_paths"
    ADD CONSTRAINT "collection_paths_path_key_key" UNIQUE ("path_key");



ALTER TABLE ONLY "public"."collection_paths"
    ADD CONSTRAINT "collection_paths_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."commercial_policy_versions"
    ADD CONSTRAINT "commercial_policy_versions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."commercial_policy_versions"
    ADD CONSTRAINT "commercial_policy_versions_policy_version_key_key" UNIQUE ("policy_version_key");



ALTER TABLE ONLY "public"."contacts"
    ADD CONSTRAINT "contacts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."context_chunks"
    ADD CONSTRAINT "context_chunks_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."coreflow_handoffs"
    ADD CONSTRAINT "coreflow_handoffs_handoff_id_key" UNIQUE ("handoff_id");



ALTER TABLE ONLY "public"."coreflow_handoffs"
    ADD CONSTRAINT "coreflow_handoffs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."coreflow_step_actions"
    ADD CONSTRAINT "coreflow_step_actions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."coreflow_step_actions"
    ADD CONSTRAINT "coreflow_step_actions_step_id_action_key_key" UNIQUE ("step_id", "action_key");



ALTER TABLE ONLY "public"."coreflow_steps"
    ADD CONSTRAINT "coreflow_steps_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."coreflow_steps"
    ADD CONSTRAINT "coreflow_steps_template_version_id_step_key_key" UNIQUE ("template_version_id", "step_key");



ALTER TABLE ONLY "public"."coreflow_template_versions"
    ADD CONSTRAINT "coreflow_template_versions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."coreflow_template_versions"
    ADD CONSTRAINT "coreflow_template_versions_template_id_version_label_key" UNIQUE ("template_id", "version_label");



ALTER TABLE ONLY "public"."coreflow_templates"
    ADD CONSTRAINT "coreflow_templates_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."coreflow_templates"
    ADD CONSTRAINT "coreflow_templates_template_key_key" UNIQUE ("template_key");



ALTER TABLE ONLY "public"."customer_artifact_deliveries"
    ADD CONSTRAINT "customer_artifact_deliveries_delivery_key_key" UNIQUE ("delivery_key");



ALTER TABLE ONLY "public"."customer_artifact_deliveries"
    ADD CONSTRAINT "customer_artifact_deliveries_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."dashboard_metrics"
    ADD CONSTRAINT "dashboard_metrics_metric_key" UNIQUE ("metric");



ALTER TABLE ONLY "public"."dashboard_metrics"
    ADD CONSTRAINT "dashboard_metrics_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."debug_log"
    ADD CONSTRAINT "debug_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."diagnostic_path_rules"
    ADD CONSTRAINT "diagnostic_path_rules_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."diagnostic_path_rules"
    ADD CONSTRAINT "diagnostic_path_rules_rule_key_key" UNIQUE ("rule_key");



ALTER TABLE ONLY "public"."diagnostic_routing"
    ADD CONSTRAINT "diagnostic_routing_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."dope_content_runs"
    ADD CONSTRAINT "dope_content_runs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."dope_optimal_profiles"
    ADD CONSTRAINT "dope_optimal_profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."dope_optimal_profiles"
    ADD CONSTRAINT "dope_optimal_profiles_profile_set_id_category_key" UNIQUE ("profile_set_id", "category");



ALTER TABLE ONLY "public"."dope_profile_matches"
    ADD CONSTRAINT "dope_profile_matches_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."dope_profile_sets"
    ADD CONSTRAINT "dope_profile_sets_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."dope_profile_sets"
    ADD CONSTRAINT "dope_profile_sets_profile_set_name_version_label_key" UNIQUE ("profile_set_name", "version_label");



ALTER TABLE ONLY "public"."gemini_runs"
    ADD CONSTRAINT "gemini_runs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."gemini_runs"
    ADD CONSTRAINT "gemini_runs_run_id_key" UNIQUE ("run_id");



ALTER TABLE ONLY "public"."intake_submissions"
    ADD CONSTRAINT "intake_submissions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."intake_submissions"
    ADD CONSTRAINT "intake_submissions_submission_id_key" UNIQUE ("submission_id");



ALTER TABLE ONLY "public"."knowledge_items"
    ADD CONSTRAINT "knowledge_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."organization_memberships"
    ADD CONSTRAINT "organization_memberships_membership_key_key" UNIQUE ("membership_key");



ALTER TABLE ONLY "public"."organization_memberships"
    ADD CONSTRAINT "organization_memberships_organization_user_key" UNIQUE ("organization_id", "user_profile_id");



ALTER TABLE ONLY "public"."organization_memberships"
    ADD CONSTRAINT "organization_memberships_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."organizations"
    ADD CONSTRAINT "organizations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payment_processor_configurations"
    ADD CONSTRAINT "payment_processor_configurations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payment_processor_configurations"
    ADD CONSTRAINT "payment_processor_configurations_processor_key_uq" UNIQUE ("processor_key");



ALTER TABLE ONLY "public"."payment_transactions"
    ADD CONSTRAINT "payment_transactions_idempotency_key_key" UNIQUE ("idempotency_key");



ALTER TABLE ONLY "public"."payment_transactions"
    ADD CONSTRAINT "payment_transactions_payment_key_key" UNIQUE ("payment_key");



ALTER TABLE ONLY "public"."payment_transactions"
    ADD CONSTRAINT "payment_transactions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."pilot_log"
    ADD CONSTRAINT "pilot_log_pilot_id_key" UNIQUE ("pilot_id");



ALTER TABLE ONLY "public"."pilot_log"
    ADD CONSTRAINT "pilot_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_approval_decisions"
    ADD CONSTRAINT "platform_approval_decisions_pkey" PRIMARY KEY ("decision_key");



ALTER TABLE ONLY "public"."platform_approval_requests"
    ADD CONSTRAINT "platform_approval_requests_approval_request_id_key" UNIQUE ("approval_request_id");



ALTER TABLE ONLY "public"."platform_approval_requests"
    ADD CONSTRAINT "platform_approval_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_approval_states"
    ADD CONSTRAINT "platform_approval_states_pkey" PRIMARY KEY ("approval_state_key");



ALTER TABLE ONLY "public"."platform_artifact_links"
    ADD CONSTRAINT "platform_artifact_links_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_artifact_versions"
    ADD CONSTRAINT "platform_artifact_versions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_artifacts"
    ADD CONSTRAINT "platform_artifacts_artifact_key_key" UNIQUE ("artifact_key");



ALTER TABLE ONLY "public"."platform_artifacts"
    ADD CONSTRAINT "platform_artifacts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_automation_actions"
    ADD CONSTRAINT "platform_automation_actions_pkey" PRIMARY KEY ("action_key");



ALTER TABLE ONLY "public"."platform_automation_events"
    ADD CONSTRAINT "platform_automation_events_pkey" PRIMARY KEY ("event_key");



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "platform_automation_executions_execution_key_key" UNIQUE ("execution_key");



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "platform_automation_executions_idempotency_key_key" UNIQUE ("idempotency_key");



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "platform_automation_executions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_automation_invocations"
    ADD CONSTRAINT "platform_automation_invocations_idempotency_unique" UNIQUE ("idempotency_key");



ALTER TABLE ONLY "public"."platform_automation_invocations"
    ADD CONSTRAINT "platform_automation_invocations_pkey" PRIMARY KEY ("invocation_key");



ALTER TABLE ONLY "public"."platform_automation_retry_policies"
    ADD CONSTRAINT "platform_automation_retry_policies_pkey" PRIMARY KEY ("retry_policy_key");



ALTER TABLE ONLY "public"."platform_automation_rules"
    ADD CONSTRAINT "platform_automation_rules_pkey" PRIMARY KEY ("rule_key");



ALTER TABLE ONLY "public"."platform_automation_work_queue"
    ADD CONSTRAINT "platform_automation_work_queue_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_automation_work_queue"
    ADD CONSTRAINT "platform_automation_work_queue_work_queue_id_key" UNIQUE ("work_queue_id");



ALTER TABLE ONLY "public"."platform_environments"
    ADD CONSTRAINT "platform_environments_pkey" PRIMARY KEY ("environment_key");



ALTER TABLE ONLY "public"."platform_operator_actions"
    ADD CONSTRAINT "platform_operator_actions_operator_action_id_key" UNIQUE ("operator_action_id");



ALTER TABLE ONLY "public"."platform_operator_actions"
    ADD CONSTRAINT "platform_operator_actions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_roles"
    ADD CONSTRAINT "platform_roles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_roles"
    ADD CONSTRAINT "platform_roles_role_key_key" UNIQUE ("role_key");



ALTER TABLE ONLY "public"."platform_user_profiles"
    ADD CONSTRAINT "platform_user_profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_user_profiles"
    ADD CONSTRAINT "platform_user_profiles_user_id_key" UNIQUE ("user_id");



ALTER TABLE ONLY "public"."platform_workflow_states"
    ADD CONSTRAINT "platform_workflow_states_pkey" PRIMARY KEY ("state_key");



ALTER TABLE ONLY "public"."platform_workflow_status_mappings"
    ADD CONSTRAINT "platform_workflow_status_mapp_source_table_source_column_so_key" UNIQUE ("source_table", "source_column", "source_value");



ALTER TABLE ONLY "public"."platform_workflow_status_mappings"
    ADD CONSTRAINT "platform_workflow_status_mappings_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_workflow_transitions"
    ADD CONSTRAINT "platform_workflow_transitions_from_state_key_to_state_key_key" UNIQUE ("from_state_key", "to_state_key");



ALTER TABLE ONLY "public"."platform_workflow_transitions"
    ADD CONSTRAINT "platform_workflow_transitions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."platform_workflow_transitions"
    ADD CONSTRAINT "platform_workflow_transitions_transition_key_key" UNIQUE ("transition_key");



ALTER TABLE ONLY "public"."program_enrollments"
    ADD CONSTRAINT "program_enrollments_enrollment_key_key" UNIQUE ("enrollment_key");



ALTER TABLE ONLY "public"."program_enrollments"
    ADD CONSTRAINT "program_enrollments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."program_enrollments"
    ADD CONSTRAINT "program_enrollments_purchase_key_key" UNIQUE ("purchase_key");



ALTER TABLE ONLY "public"."qa_test_log"
    ADD CONSTRAINT "qa_test_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."qa_test_log"
    ADD CONSTRAINT "qa_test_log_test_id_key" UNIQUE ("test_id");



ALTER TABLE ONLY "public"."readiness_snapshots"
    ADD CONSTRAINT "readiness_snapshots_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."readiness_snapshots"
    ADD CONSTRAINT "readiness_snapshots_snapshot_id_key" UNIQUE ("snapshot_id");



ALTER TABLE ONLY "public"."reference_import_batches"
    ADD CONSTRAINT "reference_import_batches_batch_id_key" UNIQUE ("batch_id");



ALTER TABLE ONLY "public"."reference_import_batches"
    ADD CONSTRAINT "reference_import_batches_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."release_log"
    ADD CONSTRAINT "release_log_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."release_log"
    ADD CONSTRAINT "release_log_release_id_key" UNIQUE ("release_id");



ALTER TABLE ONLY "public"."review_queue"
    ADD CONSTRAINT "review_queue_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."review_queue"
    ADD CONSTRAINT "review_queue_review_id_key" UNIQUE ("review_id");



ALTER TABLE ONLY "public"."rubric_dimensions"
    ADD CONSTRAINT "rubric_dimensions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."rubric_dimensions"
    ADD CONSTRAINT "rubric_dimensions_rubric_id_dimension_key_key" UNIQUE ("rubric_id", "dimension_key");



ALTER TABLE ONLY "public"."rubric_scores"
    ADD CONSTRAINT "rubric_scores_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."rubrics"
    ADD CONSTRAINT "rubrics_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."rubrics"
    ADD CONSTRAINT "rubrics_rubric_key_key" UNIQUE ("rubric_key");



ALTER TABLE ONLY "public"."services"
    ADD CONSTRAINT "services_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."source_documents"
    ADD CONSTRAINT "source_documents_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tub_entry_packets"
    ADD CONSTRAINT "tub_entry_packets_packet_id_key" UNIQUE ("packet_id");



ALTER TABLE ONLY "public"."tub_entry_packets"
    ADD CONSTRAINT "tub_entry_packets_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tub_questions"
    ADD CONSTRAINT "tub_questions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tub_questions"
    ADD CONSTRAINT "tub_questions_section_id_question_key_key" UNIQUE ("section_id", "question_key");



ALTER TABLE ONLY "public"."tub_sections"
    ADD CONSTRAINT "tub_sections_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tub_sections"
    ADD CONSTRAINT "tub_sections_template_version_id_section_key_key" UNIQUE ("template_version_id", "section_key");



ALTER TABLE ONLY "public"."tub_template_versions"
    ADD CONSTRAINT "tub_template_versions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tub_template_versions"
    ADD CONSTRAINT "tub_template_versions_template_id_version_label_key" UNIQUE ("template_id", "version_label");



ALTER TABLE ONLY "public"."tub_templates"
    ADD CONSTRAINT "tub_templates_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."tub_templates"
    ADD CONSTRAINT "tub_templates_template_key_key" UNIQUE ("template_key");



ALTER TABLE ONLY "public"."checkout_policy_acceptances"
    ADD CONSTRAINT "uq_checkout_policy_enrollment_version" UNIQUE ("enrollment_id", "policy_version_id");



ALTER TABLE ONLY "public"."customer_artifact_deliveries"
    ADD CONSTRAINT "uq_customer_artifact_delivery_enrollment_artifact" UNIQUE ("enrollment_id", "artifact_id");



CREATE INDEX "idx_action_queue_due_at" ON "public"."action_queue" USING "btree" ("due_at");



CREATE INDEX "idx_action_queue_status" ON "public"."action_queue" USING "btree" ("status");



CREATE INDEX "idx_checkout_policy_acceptances_enrollment" ON "public"."checkout_policy_acceptances" USING "btree" ("enrollment_id", "accepted_at");



CREATE INDEX "idx_checkout_policy_acceptances_organization" ON "public"."checkout_policy_acceptances" USING "btree" ("organization_id", "accepted_at");



CREATE UNIQUE INDEX "idx_commercial_policy_versions_one_active" ON "public"."commercial_policy_versions" USING "btree" ("policy_key", "environment") WHERE ("policy_status" = 'active'::"text");



CREATE INDEX "idx_commercial_policy_versions_status" ON "public"."commercial_policy_versions" USING "btree" ("policy_key", "environment", "policy_status");



CREATE INDEX "idx_context_chunks_embedding_status" ON "public"."context_chunks" USING "btree" ("embedding_status");



CREATE INDEX "idx_context_chunks_org" ON "public"."context_chunks" USING "btree" ("organization_id");



CREATE INDEX "idx_coreflow_handoffs_status" ON "public"."coreflow_handoffs" USING "btree" ("coreflow_record_status");



CREATE INDEX "idx_coreflow_handoffs_submission_id" ON "public"."coreflow_handoffs" USING "btree" ("submission_id");



CREATE INDEX "idx_customer_artifact_deliveries_enrollment" ON "public"."customer_artifact_deliveries" USING "btree" ("enrollment_id", "delivery_status");



CREATE INDEX "idx_customer_artifact_deliveries_organization" ON "public"."customer_artifact_deliveries" USING "btree" ("organization_id", "delivery_status");



CREATE INDEX "idx_customer_artifact_deliveries_visible" ON "public"."customer_artifact_deliveries" USING "btree" ("organization_id", "customer_visible") WHERE ("customer_visible" = true);



CREATE INDEX "idx_diagnostic_routing_status" ON "public"."diagnostic_routing" USING "btree" ("status");



CREATE INDEX "idx_diagnostic_routing_submission_id" ON "public"."diagnostic_routing" USING "btree" ("submission_id");



CREATE INDEX "idx_dope_content_runs_organization_id" ON "public"."dope_content_runs" USING "btree" ("organization_id");



CREATE INDEX "idx_dope_content_runs_review_status" ON "public"."dope_content_runs" USING "btree" ("review_status");



CREATE INDEX "idx_dope_optimal_profiles_category" ON "public"."dope_optimal_profiles" USING "btree" ("category");



CREATE INDEX "idx_dope_profile_matches_organization_id" ON "public"."dope_profile_matches" USING "btree" ("organization_id");



CREATE INDEX "idx_dope_profile_matches_submission_id" ON "public"."dope_profile_matches" USING "btree" ("intake_submission_id");



CREATE INDEX "idx_gemini_runs_status" ON "public"."gemini_runs" USING "btree" ("status");



CREATE INDEX "idx_gemini_runs_submission" ON "public"."gemini_runs" USING "btree" ("submission_id");



CREATE INDEX "idx_gemini_runs_type" ON "public"."gemini_runs" USING "btree" ("run_type");



CREATE INDEX "idx_intake_submissions_routing_status" ON "public"."intake_submissions" USING "btree" ("routing_status");



CREATE INDEX "idx_intake_submissions_submission_id" ON "public"."intake_submissions" USING "btree" ("submission_id");



CREATE INDEX "idx_intake_submissions_submitted_at" ON "public"."intake_submissions" USING "btree" ("submitted_at" DESC);



CREATE INDEX "idx_knowledge_items_approval" ON "public"."knowledge_items" USING "btree" ("approval_status");



CREATE INDEX "idx_knowledge_items_org_type" ON "public"."knowledge_items" USING "btree" ("organization_id", "item_type");



CREATE INDEX "idx_organization_memberships_active" ON "public"."organization_memberships" USING "btree" ("organization_id", "user_profile_id") WHERE ("membership_status" = 'active'::"text");



CREATE INDEX "idx_organization_memberships_organization" ON "public"."organization_memberships" USING "btree" ("organization_id", "membership_status");



CREATE INDEX "idx_organization_memberships_role" ON "public"."organization_memberships" USING "btree" ("role_id", "membership_status");



CREATE INDEX "idx_organization_memberships_user_profile" ON "public"."organization_memberships" USING "btree" ("user_profile_id", "membership_status");



CREATE INDEX "idx_payment_transactions_enrollment" ON "public"."payment_transactions" USING "btree" ("enrollment_id", "transaction_status");



CREATE INDEX "idx_payment_transactions_environment" ON "public"."payment_transactions" USING "btree" ("environment", "transaction_status");



CREATE INDEX "idx_payment_transactions_organization" ON "public"."payment_transactions" USING "btree" ("organization_id", "transaction_status");



CREATE INDEX "idx_payment_transactions_purchase" ON "public"."payment_transactions" USING "btree" ("purchase_key");



CREATE INDEX "idx_payment_transactions_status" ON "public"."payment_transactions" USING "btree" ("transaction_status", "created_at");



CREATE INDEX "idx_platform_artifact_versions_artifact" ON "public"."platform_artifact_versions" USING "btree" ("artifact_id");



CREATE INDEX "idx_platform_artifact_versions_current" ON "public"."platform_artifact_versions" USING "btree" ("artifact_id", "is_current") WHERE ("is_current" = true);



CREATE UNIQUE INDEX "idx_platform_artifact_versions_one_current" ON "public"."platform_artifact_versions" USING "btree" ("artifact_id") WHERE ("is_current" = true);



CREATE INDEX "idx_platform_artifact_versions_release" ON "public"."platform_artifact_versions" USING "btree" ("release_id");



CREATE INDEX "idx_platform_automation_executions_parent" ON "public"."platform_automation_executions" USING "btree" ("parent_execution_key", "execution_attempt", "created_at") WHERE ("parent_execution_key" IS NOT NULL);



CREATE INDEX "idx_platform_automation_work_queue_dispatch_ready" ON "public"."platform_automation_work_queue" USING "btree" ("environment", "scheduled_for", "created_at", "id") WHERE ("queue_status" = 'queued'::"text");



CREATE INDEX "idx_platform_roles_organization" ON "public"."platform_roles" USING "btree" ("organization_id", "role_status") WHERE ("organization_id" IS NOT NULL);



CREATE INDEX "idx_platform_roles_scope" ON "public"."platform_roles" USING "btree" ("role_scope", "role_status");



CREATE INDEX "idx_platform_roles_system" ON "public"."platform_roles" USING "btree" ("is_system_role", "role_status") WHERE ("is_system_role" = true);



CREATE INDEX "idx_platform_user_profiles_display_name" ON "public"."platform_user_profiles" USING "btree" ("display_name") WHERE ("display_name" IS NOT NULL);



CREATE INDEX "idx_platform_user_profiles_status" ON "public"."platform_user_profiles" USING "btree" ("profile_status");



CREATE INDEX "idx_program_enrollments_environment" ON "public"."program_enrollments" USING "btree" ("environment", "enrollment_status");



CREATE INDEX "idx_program_enrollments_intake" ON "public"."program_enrollments" USING "btree" ("intake_submission_id") WHERE ("intake_submission_id" IS NOT NULL);



CREATE INDEX "idx_program_enrollments_organization" ON "public"."program_enrollments" USING "btree" ("organization_id", "enrollment_status");



CREATE INDEX "idx_program_enrollments_payment_status" ON "public"."program_enrollments" USING "btree" ("payment_status");



CREATE INDEX "idx_program_enrollments_user_profile" ON "public"."program_enrollments" USING "btree" ("user_profile_id", "enrollment_status");



CREATE INDEX "idx_readiness_snapshots_status" ON "public"."readiness_snapshots" USING "btree" ("status");



CREATE INDEX "idx_readiness_snapshots_submission_id" ON "public"."readiness_snapshots" USING "btree" ("submission_id");



CREATE INDEX "idx_review_queue_priority" ON "public"."review_queue" USING "btree" ("priority");



CREATE INDEX "idx_review_queue_status" ON "public"."review_queue" USING "btree" ("status");



CREATE INDEX "idx_rubric_scores_org" ON "public"."rubric_scores" USING "btree" ("organization_id");



CREATE INDEX "idx_rubric_scores_submission" ON "public"."rubric_scores" USING "btree" ("submission_id");



CREATE INDEX "idx_tub_entry_packets_status" ON "public"."tub_entry_packets" USING "btree" ("packet_status");



CREATE INDEX "idx_tub_entry_packets_submission_id" ON "public"."tub_entry_packets" USING "btree" ("submission_id");



CREATE UNIQUE INDEX "platform_operator_actions_approval_request_id_unique" ON "public"."platform_operator_actions" USING "btree" ("approval_request_id") WHERE ("approval_request_id" IS NOT NULL);



CREATE UNIQUE INDEX "uq_payment_transactions_processor_event" ON "public"."payment_transactions" USING "btree" ("processor_key", "processor_event_id") WHERE ("processor_event_id" IS NOT NULL);



CREATE UNIQUE INDEX "uq_payment_transactions_processor_transaction_type" ON "public"."payment_transactions" USING "btree" ("processor_key", "processor_transaction_id", "transaction_type") WHERE ("processor_transaction_id" IS NOT NULL);



CREATE UNIQUE INDEX "ux_platform_approval_requests_review_queue_source" ON "public"."platform_approval_requests" USING "btree" ("source_record_id") WHERE ("source_table" = 'review_queue'::"text");



CREATE UNIQUE INDEX "ux_review_queue_submission_id_not_null" ON "public"."review_queue" USING "btree" ("submission_id") WHERE ("submission_id" IS NOT NULL);



CREATE OR REPLACE TRIGGER "trg_acceptance_matrix_updated_at" BEFORE UPDATE ON "public"."acceptance_matrix" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_action_queue_updated_at" BEFORE UPDATE ON "public"."action_queue" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_checkout_policy_acceptances_updated_at" BEFORE UPDATE ON "public"."checkout_policy_acceptances" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_checkout_policy_acceptances_validate_links" BEFORE INSERT OR UPDATE OF "policy_version_id", "enrollment_id", "organization_id", "user_profile_id", "purchase_key", "policy_version_key_snapshot", "policy_title_snapshot", "acknowledgment_text_snapshot", "environment" ON "public"."checkout_policy_acceptances" FOR EACH ROW EXECUTE FUNCTION "public"."validate_checkout_policy_acceptance_links"();



CREATE OR REPLACE TRIGGER "trg_commercial_policy_versions_updated_at" BEFORE UPDATE ON "public"."commercial_policy_versions" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_contacts_updated_at" BEFORE UPDATE ON "public"."contacts" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_context_chunks_updated_at" BEFORE UPDATE ON "public"."context_chunks" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_coreflow_handoffs_updated_at" BEFORE UPDATE ON "public"."coreflow_handoffs" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_coreflow_step_actions_updated_at" BEFORE UPDATE ON "public"."coreflow_step_actions" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_coreflow_steps_updated_at" BEFORE UPDATE ON "public"."coreflow_steps" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_coreflow_template_versions_updated_at" BEFORE UPDATE ON "public"."coreflow_template_versions" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_coreflow_templates_updated_at" BEFORE UPDATE ON "public"."coreflow_templates" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_customer_artifact_deliveries_updated_at" BEFORE UPDATE ON "public"."customer_artifact_deliveries" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_customer_artifact_deliveries_validate_links" BEFORE INSERT OR UPDATE OF "enrollment_id", "organization_id", "artifact_id", "artifact_version_id", "delivery_status", "customer_visible", "environment" ON "public"."customer_artifact_deliveries" FOR EACH ROW EXECUTE FUNCTION "public"."validate_customer_artifact_delivery_links"();



CREATE OR REPLACE TRIGGER "trg_diagnostic_routing_updated_at" BEFORE UPDATE ON "public"."diagnostic_routing" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_intake_submissions_updated_at" BEFORE UPDATE ON "public"."intake_submissions" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_knowledge_items_updated_at" BEFORE UPDATE ON "public"."knowledge_items" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_organization_memberships_updated_at" BEFORE UPDATE ON "public"."organization_memberships" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_organizations_updated_at" BEFORE UPDATE ON "public"."organizations" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_payment_transactions_card_data_exclusion" BEFORE INSERT OR UPDATE ON "public"."payment_transactions" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_payment_card_data_exclusion"();



CREATE OR REPLACE TRIGGER "trg_payment_transactions_updated_at" BEFORE UPDATE ON "public"."payment_transactions" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_payment_transactions_validate_enrollment" BEFORE INSERT OR UPDATE OF "enrollment_id", "purchase_key", "organization_id", "transaction_type", "amount", "currency_code" ON "public"."payment_transactions" FOR EACH ROW EXECUTE FUNCTION "public"."validate_payment_transaction_enrollment"();



CREATE OR REPLACE TRIGGER "trg_pilot_log_updated_at" BEFORE UPDATE ON "public"."pilot_log" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_platform_artifact_links_updated_at" BEFORE UPDATE ON "public"."platform_artifact_links" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_platform_artifact_versions_updated_at" BEFORE UPDATE ON "public"."platform_artifact_versions" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_platform_artifacts_updated_at" BEFORE UPDATE ON "public"."platform_artifacts" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_platform_roles_updated_at" BEFORE UPDATE ON "public"."platform_roles" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_platform_user_profiles_updated_at" BEFORE UPDATE ON "public"."platform_user_profiles" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_program_enrollments_updated_at" BEFORE UPDATE ON "public"."program_enrollments" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_program_enrollments_validate_tenant_links" BEFORE INSERT OR UPDATE OF "organization_id", "user_profile_id", "primary_contact_id", "intake_submission_id" ON "public"."program_enrollments" FOR EACH ROW EXECUTE FUNCTION "public"."validate_program_enrollment_tenant_links"();



CREATE OR REPLACE TRIGGER "trg_readiness_snapshots_updated_at" BEFORE UPDATE ON "public"."readiness_snapshots" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_reference_import_batches_updated_at" BEFORE UPDATE ON "public"."reference_import_batches" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_release_log_updated_at" BEFORE UPDATE ON "public"."release_log" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_review_queue_updated_at" BEFORE UPDATE ON "public"."review_queue" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_rubrics_updated_at" BEFORE UPDATE ON "public"."rubrics" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_services_updated_at" BEFORE UPDATE ON "public"."services" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_source_documents_updated_at" BEFORE UPDATE ON "public"."source_documents" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_tub_entry_packets_updated_at" BEFORE UPDATE ON "public"."tub_entry_packets" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



ALTER TABLE ONLY "public"."action_queue"
    ADD CONSTRAINT "action_queue_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."action_queue"
    ADD CONSTRAINT "action_queue_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."action_queue"
    ADD CONSTRAINT "action_queue_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."audit_log"
    ADD CONSTRAINT "audit_log_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."checkout_policy_acceptances"
    ADD CONSTRAINT "checkout_policy_acceptances_enrollment_id_fkey" FOREIGN KEY ("enrollment_id") REFERENCES "public"."program_enrollments"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."checkout_policy_acceptances"
    ADD CONSTRAINT "checkout_policy_acceptances_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."checkout_policy_acceptances"
    ADD CONSTRAINT "checkout_policy_acceptances_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."checkout_policy_acceptances"
    ADD CONSTRAINT "checkout_policy_acceptances_policy_version_id_fkey" FOREIGN KEY ("policy_version_id") REFERENCES "public"."commercial_policy_versions"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."checkout_policy_acceptances"
    ADD CONSTRAINT "checkout_policy_acceptances_user_profile_id_fkey" FOREIGN KEY ("user_profile_id") REFERENCES "public"."platform_user_profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."commercial_policy_versions"
    ADD CONSTRAINT "commercial_policy_versions_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."contacts"
    ADD CONSTRAINT "contacts_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."contacts"
    ADD CONSTRAINT "contacts_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."context_chunks"
    ADD CONSTRAINT "context_chunks_knowledge_item_id_fkey" FOREIGN KEY ("knowledge_item_id") REFERENCES "public"."knowledge_items"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."context_chunks"
    ADD CONSTRAINT "context_chunks_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."context_chunks"
    ADD CONSTRAINT "context_chunks_source_document_id_fkey" FOREIGN KEY ("source_document_id") REFERENCES "public"."source_documents"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."coreflow_handoffs"
    ADD CONSTRAINT "coreflow_handoffs_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."coreflow_handoffs"
    ADD CONSTRAINT "coreflow_handoffs_packet_id_fkey" FOREIGN KEY ("packet_id") REFERENCES "public"."tub_entry_packets"("packet_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."coreflow_handoffs"
    ADD CONSTRAINT "coreflow_handoffs_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."coreflow_step_actions"
    ADD CONSTRAINT "coreflow_step_actions_step_id_fkey" FOREIGN KEY ("step_id") REFERENCES "public"."coreflow_steps"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."coreflow_steps"
    ADD CONSTRAINT "coreflow_steps_template_version_id_fkey" FOREIGN KEY ("template_version_id") REFERENCES "public"."coreflow_template_versions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."coreflow_template_versions"
    ADD CONSTRAINT "coreflow_template_versions_template_id_fkey" FOREIGN KEY ("template_id") REFERENCES "public"."coreflow_templates"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."coreflow_templates"
    ADD CONSTRAINT "coreflow_templates_source_document_id_fkey" FOREIGN KEY ("source_document_id") REFERENCES "public"."source_documents"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."customer_artifact_deliveries"
    ADD CONSTRAINT "customer_artifact_deliveries_artifact_id_fkey" FOREIGN KEY ("artifact_id") REFERENCES "public"."platform_artifacts"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."customer_artifact_deliveries"
    ADD CONSTRAINT "customer_artifact_deliveries_artifact_version_id_fkey" FOREIGN KEY ("artifact_version_id") REFERENCES "public"."platform_artifact_versions"("id") ON DELETE RESTRICT;



ALTER TABLE ONLY "public"."customer_artifact_deliveries"
    ADD CONSTRAINT "customer_artifact_deliveries_enrollment_id_fkey" FOREIGN KEY ("enrollment_id") REFERENCES "public"."program_enrollments"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."customer_artifact_deliveries"
    ADD CONSTRAINT "customer_artifact_deliveries_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."customer_artifact_deliveries"
    ADD CONSTRAINT "customer_artifact_deliveries_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."dashboard_metrics"
    ADD CONSTRAINT "dashboard_metrics_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."debug_log"
    ADD CONSTRAINT "debug_log_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."diagnostic_path_rules"
    ADD CONSTRAINT "diagnostic_path_rules_recommended_path_key_fkey" FOREIGN KEY ("recommended_path_key") REFERENCES "public"."collection_paths"("path_key") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."diagnostic_routing"
    ADD CONSTRAINT "diagnostic_routing_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."diagnostic_routing"
    ADD CONSTRAINT "diagnostic_routing_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."dope_content_runs"
    ADD CONSTRAINT "dope_content_runs_dope_profile_match_id_fkey" FOREIGN KEY ("dope_profile_match_id") REFERENCES "public"."dope_profile_matches"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."dope_content_runs"
    ADD CONSTRAINT "dope_content_runs_gemini_run_id_fkey" FOREIGN KEY ("gemini_run_id") REFERENCES "public"."gemini_runs"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."dope_content_runs"
    ADD CONSTRAINT "dope_content_runs_intake_submission_id_fkey" FOREIGN KEY ("intake_submission_id") REFERENCES "public"."intake_submissions"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."dope_content_runs"
    ADD CONSTRAINT "dope_content_runs_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."dope_optimal_profiles"
    ADD CONSTRAINT "dope_optimal_profiles_profile_set_id_fkey" FOREIGN KEY ("profile_set_id") REFERENCES "public"."dope_profile_sets"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."dope_profile_matches"
    ADD CONSTRAINT "dope_profile_matches_intake_submission_id_fkey" FOREIGN KEY ("intake_submission_id") REFERENCES "public"."intake_submissions"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."dope_profile_matches"
    ADD CONSTRAINT "dope_profile_matches_matched_profile_id_fkey" FOREIGN KEY ("matched_profile_id") REFERENCES "public"."dope_optimal_profiles"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."dope_profile_matches"
    ADD CONSTRAINT "dope_profile_matches_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."dope_profile_matches"
    ADD CONSTRAINT "dope_profile_matches_profile_set_id_fkey" FOREIGN KEY ("profile_set_id") REFERENCES "public"."dope_profile_sets"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "fk_automation_execution_action" FOREIGN KEY ("action_key") REFERENCES "public"."platform_automation_actions"("action_key");



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "fk_automation_execution_event" FOREIGN KEY ("event_key") REFERENCES "public"."platform_automation_events"("event_key");



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "fk_automation_execution_parent" FOREIGN KEY ("parent_execution_key") REFERENCES "public"."platform_automation_executions"("execution_key");



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "fk_automation_execution_retry_policy" FOREIGN KEY ("retry_policy_key") REFERENCES "public"."platform_automation_retry_policies"("retry_policy_key");



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "fk_automation_execution_rule" FOREIGN KEY ("rule_key") REFERENCES "public"."platform_automation_rules"("rule_key");



ALTER TABLE ONLY "public"."platform_automation_rules"
    ADD CONSTRAINT "fk_automation_rule_action" FOREIGN KEY ("action_key") REFERENCES "public"."platform_automation_actions"("action_key");



ALTER TABLE ONLY "public"."platform_automation_rules"
    ADD CONSTRAINT "fk_automation_rule_event" FOREIGN KEY ("event_key") REFERENCES "public"."platform_automation_events"("event_key");



ALTER TABLE ONLY "public"."platform_automation_rules"
    ADD CONSTRAINT "fk_automation_rule_retry_policy" FOREIGN KEY ("retry_policy_key") REFERENCES "public"."platform_automation_retry_policies"("retry_policy_key");



ALTER TABLE ONLY "public"."platform_automation_retry_policies"
    ADD CONSTRAINT "fk_retry_policy_escalation_action" FOREIGN KEY ("escalation_action_key") REFERENCES "public"."platform_automation_actions"("action_key");



ALTER TABLE ONLY "public"."platform_automation_work_queue"
    ADD CONSTRAINT "fk_work_queue_execution" FOREIGN KEY ("execution_key") REFERENCES "public"."platform_automation_executions"("execution_key");



ALTER TABLE ONLY "public"."gemini_runs"
    ADD CONSTRAINT "gemini_runs_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."gemini_runs"
    ADD CONSTRAINT "gemini_runs_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."intake_submissions"
    ADD CONSTRAINT "intake_submissions_contact_id_fkey" FOREIGN KEY ("contact_id") REFERENCES "public"."contacts"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."intake_submissions"
    ADD CONSTRAINT "intake_submissions_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."intake_submissions"
    ADD CONSTRAINT "intake_submissions_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."knowledge_items"
    ADD CONSTRAINT "knowledge_items_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."knowledge_items"
    ADD CONSTRAINT "knowledge_items_source_document_id_fkey" FOREIGN KEY ("source_document_id") REFERENCES "public"."source_documents"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."organization_memberships"
    ADD CONSTRAINT "organization_memberships_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."organization_memberships"
    ADD CONSTRAINT "organization_memberships_role_id_fkey" FOREIGN KEY ("role_id") REFERENCES "public"."platform_roles"("id");



ALTER TABLE ONLY "public"."organization_memberships"
    ADD CONSTRAINT "organization_memberships_user_profile_id_fkey" FOREIGN KEY ("user_profile_id") REFERENCES "public"."platform_user_profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."organizations"
    ADD CONSTRAINT "organizations_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."payment_transactions"
    ADD CONSTRAINT "payment_transactions_enrollment_id_fkey" FOREIGN KEY ("enrollment_id") REFERENCES "public"."program_enrollments"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."payment_transactions"
    ADD CONSTRAINT "payment_transactions_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."payment_transactions"
    ADD CONSTRAINT "payment_transactions_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."payment_transactions"
    ADD CONSTRAINT "payment_transactions_purchase_key_fkey" FOREIGN KEY ("purchase_key") REFERENCES "public"."program_enrollments"("purchase_key");



ALTER TABLE ONLY "public"."pilot_log"
    ADD CONSTRAINT "pilot_log_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."pilot_log"
    ADD CONSTRAINT "pilot_log_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."platform_approval_decisions"
    ADD CONSTRAINT "platform_approval_decisions_target_approval_state_key_fkey" FOREIGN KEY ("target_approval_state_key") REFERENCES "public"."platform_approval_states"("approval_state_key");



ALTER TABLE ONLY "public"."platform_approval_requests"
    ADD CONSTRAINT "platform_approval_requests_approval_state_key_fkey" FOREIGN KEY ("approval_state_key") REFERENCES "public"."platform_approval_states"("approval_state_key");



ALTER TABLE ONLY "public"."platform_approval_requests"
    ADD CONSTRAINT "platform_approval_requests_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."platform_artifact_links"
    ADD CONSTRAINT "platform_artifact_links_artifact_id_fkey" FOREIGN KEY ("artifact_id") REFERENCES "public"."platform_artifacts"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."platform_artifact_links"
    ADD CONSTRAINT "platform_artifact_links_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."platform_artifact_links"
    ADD CONSTRAINT "platform_artifact_links_execution_key_fkey" FOREIGN KEY ("execution_key") REFERENCES "public"."platform_automation_executions"("execution_key") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."platform_artifact_links"
    ADD CONSTRAINT "platform_artifact_links_release_id_fkey" FOREIGN KEY ("release_id") REFERENCES "public"."release_log"("release_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."platform_artifact_links"
    ADD CONSTRAINT "platform_artifact_links_source_document_id_fkey" FOREIGN KEY ("source_document_id") REFERENCES "public"."source_documents"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."platform_artifact_links"
    ADD CONSTRAINT "platform_artifact_links_test_id_fkey" FOREIGN KEY ("test_id") REFERENCES "public"."qa_test_log"("test_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."platform_artifact_versions"
    ADD CONSTRAINT "platform_artifact_versions_artifact_id_fkey" FOREIGN KEY ("artifact_id") REFERENCES "public"."platform_artifacts"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."platform_artifact_versions"
    ADD CONSTRAINT "platform_artifact_versions_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."platform_artifact_versions"
    ADD CONSTRAINT "platform_artifact_versions_release_id_fkey" FOREIGN KEY ("release_id") REFERENCES "public"."release_log"("release_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."platform_artifacts"
    ADD CONSTRAINT "platform_artifacts_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."platform_automation_executions"
    ADD CONSTRAINT "platform_automation_executions_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."platform_automation_invocations"
    ADD CONSTRAINT "platform_automation_invocations_action_fk" FOREIGN KEY ("action_key") REFERENCES "public"."platform_automation_actions"("action_key");



ALTER TABLE ONLY "public"."platform_automation_invocations"
    ADD CONSTRAINT "platform_automation_invocations_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."platform_automation_invocations"
    ADD CONSTRAINT "platform_automation_invocations_execution_fk" FOREIGN KEY ("execution_key") REFERENCES "public"."platform_automation_executions"("execution_key");



ALTER TABLE ONLY "public"."platform_automation_invocations"
    ADD CONSTRAINT "platform_automation_invocations_work_queue_fk" FOREIGN KEY ("work_queue_id") REFERENCES "public"."platform_automation_work_queue"("work_queue_id");



ALTER TABLE ONLY "public"."platform_automation_work_queue"
    ADD CONSTRAINT "platform_automation_work_queue_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."platform_operator_actions"
    ADD CONSTRAINT "platform_operator_actions_approval_request_id_fkey" FOREIGN KEY ("approval_request_id") REFERENCES "public"."platform_approval_requests"("approval_request_id");



ALTER TABLE ONLY "public"."platform_operator_actions"
    ADD CONSTRAINT "platform_operator_actions_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."platform_roles"
    ADD CONSTRAINT "platform_roles_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."platform_user_profiles"
    ADD CONSTRAINT "platform_user_profiles_user_id_fkey" FOREIGN KEY ("user_id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."platform_workflow_status_mappings"
    ADD CONSTRAINT "platform_workflow_status_mappings_normalized_state_key_fkey" FOREIGN KEY ("normalized_state_key") REFERENCES "public"."platform_workflow_states"("state_key");



ALTER TABLE ONLY "public"."platform_workflow_transitions"
    ADD CONSTRAINT "platform_workflow_transitions_from_state_key_fkey" FOREIGN KEY ("from_state_key") REFERENCES "public"."platform_workflow_states"("state_key");



ALTER TABLE ONLY "public"."platform_workflow_transitions"
    ADD CONSTRAINT "platform_workflow_transitions_to_state_key_fkey" FOREIGN KEY ("to_state_key") REFERENCES "public"."platform_workflow_states"("state_key");



ALTER TABLE ONLY "public"."program_enrollments"
    ADD CONSTRAINT "program_enrollments_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."program_enrollments"
    ADD CONSTRAINT "program_enrollments_intake_submission_id_fkey" FOREIGN KEY ("intake_submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."program_enrollments"
    ADD CONSTRAINT "program_enrollments_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."program_enrollments"
    ADD CONSTRAINT "program_enrollments_primary_contact_id_fkey" FOREIGN KEY ("primary_contact_id") REFERENCES "public"."contacts"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."program_enrollments"
    ADD CONSTRAINT "program_enrollments_user_profile_id_fkey" FOREIGN KEY ("user_profile_id") REFERENCES "public"."platform_user_profiles"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."qa_test_log"
    ADD CONSTRAINT "qa_test_log_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."readiness_snapshots"
    ADD CONSTRAINT "readiness_snapshots_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."readiness_snapshots"
    ADD CONSTRAINT "readiness_snapshots_packet_id_fkey" FOREIGN KEY ("packet_id") REFERENCES "public"."tub_entry_packets"("packet_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."readiness_snapshots"
    ADD CONSTRAINT "readiness_snapshots_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."release_log"
    ADD CONSTRAINT "release_log_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."review_queue"
    ADD CONSTRAINT "review_queue_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."review_queue"
    ADD CONSTRAINT "review_queue_packet_id_fkey" FOREIGN KEY ("packet_id") REFERENCES "public"."tub_entry_packets"("packet_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."review_queue"
    ADD CONSTRAINT "review_queue_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."rubric_dimensions"
    ADD CONSTRAINT "rubric_dimensions_rubric_id_fkey" FOREIGN KEY ("rubric_id") REFERENCES "public"."rubrics"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."rubric_scores"
    ADD CONSTRAINT "rubric_scores_dimension_id_fkey" FOREIGN KEY ("dimension_id") REFERENCES "public"."rubric_dimensions"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."rubric_scores"
    ADD CONSTRAINT "rubric_scores_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."rubric_scores"
    ADD CONSTRAINT "rubric_scores_packet_id_fkey" FOREIGN KEY ("packet_id") REFERENCES "public"."tub_entry_packets"("packet_id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."rubric_scores"
    ADD CONSTRAINT "rubric_scores_rubric_id_fkey" FOREIGN KEY ("rubric_id") REFERENCES "public"."rubrics"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."rubric_scores"
    ADD CONSTRAINT "rubric_scores_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."services"
    ADD CONSTRAINT "services_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."services"
    ADD CONSTRAINT "services_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."source_documents"
    ADD CONSTRAINT "source_documents_organization_id_fkey" FOREIGN KEY ("organization_id") REFERENCES "public"."organizations"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tub_entry_packets"
    ADD CONSTRAINT "tub_entry_packets_environment_fkey" FOREIGN KEY ("environment") REFERENCES "public"."platform_environments"("environment_key");



ALTER TABLE ONLY "public"."tub_entry_packets"
    ADD CONSTRAINT "tub_entry_packets_submission_id_fkey" FOREIGN KEY ("submission_id") REFERENCES "public"."intake_submissions"("submission_id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tub_questions"
    ADD CONSTRAINT "tub_questions_section_id_fkey" FOREIGN KEY ("section_id") REFERENCES "public"."tub_sections"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tub_sections"
    ADD CONSTRAINT "tub_sections_template_version_id_fkey" FOREIGN KEY ("template_version_id") REFERENCES "public"."tub_template_versions"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tub_template_versions"
    ADD CONSTRAINT "tub_template_versions_template_id_fkey" FOREIGN KEY ("template_id") REFERENCES "public"."tub_templates"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."tub_templates"
    ADD CONSTRAINT "tub_templates_source_document_id_fkey" FOREIGN KEY ("source_document_id") REFERENCES "public"."source_documents"("id") ON DELETE SET NULL;



ALTER TABLE "public"."acceptance_matrix" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."action_queue" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."audit_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."checkout_policy_acceptances" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "checkout_policy_acceptances_authenticated_select" ON "public"."checkout_policy_acceptances" FOR SELECT TO "authenticated" USING (("public"."current_user_is_platform_admin"() OR "public"."current_user_is_active_organization_member"("organization_id")));



ALTER TABLE "public"."collection_paths" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."commercial_policy_versions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "commercial_policy_versions_authenticated_select" ON "public"."commercial_policy_versions" FOR SELECT TO "authenticated" USING ((("policy_status" = 'active'::"text") AND ("effective_at" IS NOT NULL) AND ("effective_at" <= "now"())));



ALTER TABLE "public"."contacts" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "contacts_authenticated_select" ON "public"."contacts" FOR SELECT TO "authenticated" USING (("public"."current_user_is_platform_admin"() OR (("organization_id" IS NOT NULL) AND "public"."current_user_is_active_organization_member"("organization_id"))));



ALTER TABLE "public"."context_chunks" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."coreflow_handoffs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."coreflow_step_actions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."coreflow_steps" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."coreflow_template_versions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."coreflow_templates" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."customer_artifact_deliveries" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "customer_artifact_deliveries_authenticated_select" ON "public"."customer_artifact_deliveries" FOR SELECT TO "authenticated" USING ((("customer_visible" = true) AND ("public"."current_user_is_platform_admin"() OR "public"."current_user_is_active_organization_member"("organization_id"))));



ALTER TABLE "public"."dashboard_metrics" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."debug_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."diagnostic_path_rules" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."diagnostic_routing" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."dope_content_runs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."dope_optimal_profiles" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."dope_profile_matches" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."dope_profile_sets" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."gemini_runs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."intake_submissions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "intake_submissions_authenticated_select" ON "public"."intake_submissions" FOR SELECT TO "authenticated" USING (("public"."current_user_is_platform_admin"() OR (("organization_id" IS NOT NULL) AND "public"."current_user_is_active_organization_member"("organization_id"))));



ALTER TABLE "public"."knowledge_items" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."organization_memberships" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "organization_memberships_authenticated_select" ON "public"."organization_memberships" FOR SELECT TO "authenticated" USING ((("user_profile_id" = "public"."current_platform_user_profile_id"()) OR "public"."current_user_is_platform_admin"()));



ALTER TABLE "public"."organizations" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "organizations_authenticated_select" ON "public"."organizations" FOR SELECT TO "authenticated" USING (("public"."current_user_is_platform_admin"() OR "public"."current_user_is_active_organization_member"("id")));



ALTER TABLE "public"."payment_processor_configurations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."payment_transactions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."pilot_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_approval_decisions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_approval_requests" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_approval_states" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_artifact_links" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_artifact_versions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_artifacts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_automation_actions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_automation_events" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_automation_executions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_automation_invocations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_automation_retry_policies" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_automation_rules" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_automation_work_queue" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_environments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_operator_actions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_roles" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "platform_roles_authenticated_select" ON "public"."platform_roles" FOR SELECT TO "authenticated" USING (("public"."current_user_is_platform_admin"() OR (("role_status" = 'active'::"text") AND (("is_system_role" = true) OR (("organization_id" IS NOT NULL) AND "public"."current_user_is_active_organization_member"("organization_id"))))));



ALTER TABLE "public"."platform_user_profiles" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "platform_user_profiles_authenticated_select" ON "public"."platform_user_profiles" FOR SELECT TO "authenticated" USING ((("id" = "public"."current_platform_user_profile_id"()) OR "public"."current_user_is_platform_admin"()));



ALTER TABLE "public"."platform_workflow_states" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_workflow_status_mappings" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."platform_workflow_transitions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."program_enrollments" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "program_enrollments_authenticated_select" ON "public"."program_enrollments" FOR SELECT TO "authenticated" USING (("public"."current_user_is_platform_admin"() OR "public"."current_user_is_active_organization_member"("organization_id")));



ALTER TABLE "public"."qa_test_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."readiness_snapshots" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "readiness_snapshots_authenticated_select" ON "public"."readiness_snapshots" FOR SELECT TO "authenticated" USING (("public"."current_user_is_platform_admin"() OR (EXISTS ( SELECT 1
   FROM "public"."intake_submissions" "i"
  WHERE (("i"."submission_id" = "readiness_snapshots"."submission_id") AND ("i"."organization_id" IS NOT NULL) AND "public"."current_user_is_active_organization_member"("i"."organization_id"))))));



ALTER TABLE "public"."reference_import_batches" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."release_log" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."review_queue" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."rubric_dimensions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."rubric_scores" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."rubrics" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."services" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."source_documents" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tub_entry_packets" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tub_questions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tub_sections" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tub_template_versions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."tub_templates" ENABLE ROW LEVEL SECURITY;




ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";





GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";






















































































































































REVOKE ALL ON FUNCTION "public"."apply_first_guided_action_approved_disposition"("p_operator_action_id" "text", "p_completed_by" "text", "p_completion_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."apply_first_guided_action_approved_disposition"("p_operator_action_id" "text", "p_completed_by" "text", "p_completion_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."apply_tub_d_approved_disposition"("p_operator_action_id" "text", "p_completed_by" "text", "p_completion_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."apply_tub_d_approved_disposition"("p_operator_action_id" "text", "p_completed_by" "text", "p_completion_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."approve_and_publish_starting_point_report"("p_delivery_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_approved_by" "text", "p_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."approve_and_publish_starting_point_report"("p_delivery_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_approved_by" "text", "p_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."approve_approval_request_and_enqueue"("p_approval_request_id" "text", "p_decided_by" "text", "p_decision_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."approve_approval_request_and_enqueue"("p_approval_request_id" "text", "p_decided_by" "text", "p_decision_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."claim_next_automation_work_item"("p_environment" "text", "p_claimed_by" "text", "p_worker_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."claim_next_automation_work_item"("p_environment" "text", "p_claimed_by" "text", "p_worker_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."complete_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text", "p_invocation_result" "text", "p_response_payload" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."complete_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text", "p_invocation_result" "text", "p_response_payload" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."complete_automation_work_item"("p_work_queue_id" "text", "p_worker_name" "text", "p_execution_result" "text", "p_execution_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."complete_automation_work_item"("p_work_queue_id" "text", "p_worker_name" "text", "p_execution_result" "text", "p_execution_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."complete_customer_operator_action"("p_operator_action_id" "text", "p_completed_by" "text", "p_action_result" "text", "p_completion_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."complete_customer_operator_action"("p_operator_action_id" "text", "p_completed_by" "text", "p_action_result" "text", "p_completion_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_direct_partnership_intake"("p_idempotency_key" "text", "p_business_name" "text", "p_contact_name" "text", "p_email" "text", "p_phone" "text", "p_preferred_contact_method" "text", "p_website_url" "text", "p_location_or_service_area" "text", "p_partnership_type" "text", "p_partnership_interest" "text", "p_message" "text", "p_consent_acknowledged" boolean, "p_environment" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_direct_partnership_intake"("p_idempotency_key" "text", "p_business_name" "text", "p_contact_name" "text", "p_email" "text", "p_phone" "text", "p_preferred_contact_method" "text", "p_website_url" "text", "p_location_or_service_area" "text", "p_partnership_type" "text", "p_partnership_interest" "text", "p_message" "text", "p_consent_acknowledged" boolean, "p_environment" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_enrollment_admin_review"("p_enrollment_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_enrollment_admin_review"("p_enrollment_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_first_tub_d_entry_packet"("p_enrollment_key" "text", "p_created_by" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_first_tub_d_entry_packet"("p_enrollment_key" "text", "p_created_by" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_partnership_intake_review"("p_submission_id" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_partnership_intake_review"("p_submission_id" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."create_paya_payform_session"("p_enrollment_key" "text", "p_idempotency_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."create_paya_payform_session"("p_enrollment_key" "text", "p_idempotency_key" "text") TO "service_role";
GRANT ALL ON FUNCTION "public"."create_paya_payform_session"("p_enrollment_key" "text", "p_idempotency_key" "text") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."current_platform_user_profile_id"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."current_platform_user_profile_id"() TO "service_role";
GRANT ALL ON FUNCTION "public"."current_platform_user_profile_id"() TO "authenticated";



REVOKE ALL ON FUNCTION "public"."current_user_can_administer_organization"("p_organization_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."current_user_can_administer_organization"("p_organization_id" "uuid") TO "service_role";
GRANT ALL ON FUNCTION "public"."current_user_can_administer_organization"("p_organization_id" "uuid") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."current_user_is_active_organization_member"("p_organization_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."current_user_is_active_organization_member"("p_organization_id" "uuid") TO "service_role";
GRANT ALL ON FUNCTION "public"."current_user_is_active_organization_member"("p_organization_id" "uuid") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."current_user_is_platform_admin"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."current_user_is_platform_admin"() TO "service_role";
GRANT ALL ON FUNCTION "public"."current_user_is_platform_admin"() TO "authenticated";



REVOKE ALL ON FUNCTION "public"."dispatch_automation_retry"("p_parent_execution_key" "text", "p_dispatched_by" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."dispatch_automation_retry"("p_parent_execution_key" "text", "p_dispatched_by" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."enforce_payment_card_data_exclusion"() FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."enqueue_review_approval_required"("p_review_id" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."enqueue_review_approval_required"("p_review_id" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."execute_create_approval_request_handler"("p_invocation_key" "text", "p_worker_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."execute_create_approval_request_handler"("p_invocation_key" "text", "p_worker_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."execute_create_operator_action_handler"("p_invocation_key" "text", "p_worker_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."execute_create_operator_action_handler"("p_invocation_key" "text", "p_worker_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."fail_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text", "p_error_message" "text", "p_response_payload" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."fail_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text", "p_error_message" "text", "p_response_payload" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."fail_automation_work_item"("p_work_queue_id" "text", "p_worker_name" "text", "p_error_message" "text", "p_execution_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."fail_automation_work_item"("p_work_queue_id" "text", "p_worker_name" "text", "p_error_message" "text", "p_execution_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_first_customer_launch_snapshot"("p_enrollment_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_first_customer_launch_snapshot"("p_enrollment_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_first_customer_payment_readiness"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_first_customer_payment_readiness"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_first_customer_payment_readiness_summary"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_first_customer_payment_readiness_summary"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_my_current_guided_action"("p_enrollment_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_my_current_guided_action"("p_enrollment_key" "text") TO "service_role";
GRANT ALL ON FUNCTION "public"."get_my_current_guided_action"("p_enrollment_key" "text") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."get_payment_integration_readiness"("p_processor_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_payment_integration_readiness"("p_processor_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_payment_operations_health"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_payment_operations_health"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_payment_processor_secret_readiness"("p_processor_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_payment_processor_secret_readiness"("p_processor_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."get_payment_support_snapshot"("p_lookup_value" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."get_payment_support_snapshot"("p_lookup_value" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."payment_payload_contains_forbidden_card_data"("p_payload" "jsonb") FROM PUBLIC;



REVOKE ALL ON FUNCTION "public"."prepare_automation_action_invocation"("p_work_queue_id" "text", "p_worker_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."prepare_automation_action_invocation"("p_work_queue_id" "text", "p_worker_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."prepare_automation_invocation_record"("p_work_queue_id" "text", "p_worker_name" "text", "p_invoked_by" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."prepare_automation_invocation_record"("p_work_queue_id" "text", "p_worker_name" "text", "p_invoked_by" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."prepare_hosted_payment_attempt"("p_enrollment_key" "text", "p_idempotency_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."prepare_hosted_payment_attempt"("p_enrollment_key" "text", "p_idempotency_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."process_paya_transaction_postback"("p_event_type" "text", "p_attempt_number" integer, "p_transaction" "jsonb", "p_validation_only" boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."process_paya_transaction_postback"("p_event_type" "text", "p_attempt_number" integer, "p_transaction" "jsonb", "p_validation_only" boolean) TO "service_role";



REVOKE ALL ON FUNCTION "public"."publish_revised_starting_point_report_v2"("p_enrollment_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_published_by" "text", "p_publication_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."publish_revised_starting_point_report_v2"("p_enrollment_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_published_by" "text", "p_publication_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."record_checkout_policy_acceptance"("p_enrollment_key" "text", "p_policy_version_key" "text", "p_acceptance_method" "text", "p_accepted_by" "text", "p_metadata" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."record_checkout_policy_acceptance"("p_enrollment_key" "text", "p_policy_version_key" "text", "p_acceptance_method" "text", "p_accepted_by" "text", "p_metadata" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."record_controlled_full_refund"("p_enrollment_key" "text", "p_idempotency_key" "text", "p_refunded_by" "text", "p_refund_reason" "text", "p_metadata" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."record_controlled_full_refund"("p_enrollment_key" "text", "p_idempotency_key" "text", "p_refunded_by" "text", "p_refund_reason" "text", "p_metadata" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."record_payment_non_success"("p_idempotency_key" "text", "p_result_status" "text", "p_processor_event_id" "text", "p_processor_transaction_id" "text", "p_processor_status" "text", "p_processor_response_code" "text", "p_processor_response_message" "text", "p_raw_callback" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."record_payment_non_success"("p_idempotency_key" "text", "p_result_status" "text", "p_processor_event_id" "text", "p_processor_transaction_id" "text", "p_processor_status" "text", "p_processor_response_code" "text", "p_processor_response_message" "text", "p_raw_callback" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."register_paya_transaction_postback"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."register_paya_transaction_postback"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."register_starting_point_report"("p_enrollment_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_created_by" "text", "p_notes" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."register_starting_point_report"("p_enrollment_key" "text", "p_artifact_uri" "text", "p_checksum" "text", "p_created_by" "text", "p_notes" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."request_paya_location_info"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."request_paya_location_info"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."resolve_automation_action_handler"("p_action_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."resolve_automation_action_handler"("p_action_key" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."resolve_automation_execution_context"("p_work_queue_id" "text", "p_worker_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."resolve_automation_execution_context"("p_work_queue_id" "text", "p_worker_name" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."resolve_automation_knowledge_context"("p_work_queue_id" "text", "p_worker_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."set_updated_at"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."start_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."start_automation_invocation"("p_invocation_key" "text", "p_worker_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."start_first_30_day_guided_action"("p_enrollment_key" "text", "p_started_by" "text", "p_due_at" timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."start_first_30_day_guided_action"("p_enrollment_key" "text", "p_started_by" "text", "p_due_at" timestamp with time zone) TO "service_role";



REVOKE ALL ON FUNCTION "public"."start_first_tub_d_collection_action"("p_enrollment_key" "text", "p_started_by" "text", "p_due_at" timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."start_first_tub_d_collection_action"("p_enrollment_key" "text", "p_started_by" "text", "p_due_at" timestamp with time zone) TO "service_role";



REVOKE ALL ON FUNCTION "public"."submit_first_guided_action_response"("p_enrollment_key" "text", "p_action_id" "text", "p_response_type" "text", "p_customer_statement" "text", "p_evidence_state" "text", "p_evidence_source_type" "text", "p_evidence_reference" "text", "p_customer_note" "text", "p_confidence" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."submit_first_guided_action_response"("p_enrollment_key" "text", "p_action_id" "text", "p_response_type" "text", "p_customer_statement" "text", "p_evidence_state" "text", "p_evidence_source_type" "text", "p_evidence_reference" "text", "p_customer_note" "text", "p_confidence" "text") TO "service_role";
GRANT ALL ON FUNCTION "public"."submit_first_guided_action_response"("p_enrollment_key" "text", "p_action_id" "text", "p_response_type" "text", "p_customer_statement" "text", "p_evidence_state" "text", "p_evidence_source_type" "text", "p_evidence_reference" "text", "p_customer_note" "text", "p_confidence" "text") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."submit_first_tub_d_source_inventory"("p_enrollment_key" "text", "p_action_id" "text", "p_source_inventory" "jsonb", "p_missing_sources" "text", "p_customer_note" "text", "p_confidence" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."submit_first_tub_d_source_inventory"("p_enrollment_key" "text", "p_action_id" "text", "p_source_inventory" "jsonb", "p_missing_sources" "text", "p_customer_note" "text", "p_confidence" "text") TO "service_role";
GRANT ALL ON FUNCTION "public"."submit_first_tub_d_source_inventory"("p_enrollment_key" "text", "p_action_id" "text", "p_source_inventory" "jsonb", "p_missing_sources" "text", "p_customer_note" "text", "p_confidence" "text") TO "authenticated";



REVOKE ALL ON FUNCTION "public"."validate_automation_execution_context"("p_work_queue_id" "text", "p_worker_name" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."validate_automation_execution_context"("p_work_queue_id" "text", "p_worker_name" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."validate_checkout_policy_acceptance_links"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."validate_checkout_policy_acceptance_links"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."validate_customer_artifact_delivery_links"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."validate_customer_artifact_delivery_links"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."validate_paya_postback_basic_auth"("p_authorization_header" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."validate_paya_postback_basic_auth"("p_authorization_header" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."validate_payment_transaction_enrollment"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."validate_payment_transaction_enrollment"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."validate_program_enrollment_tenant_links"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."validate_program_enrollment_tenant_links"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."verify_payment_and_activate_enrollment"("p_idempotency_key" "text", "p_processor_event_id" "text", "p_processor_transaction_id" "text", "p_processor_status" "text", "p_processor_response_code" "text", "p_processor_response_message" "text", "p_raw_callback" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."verify_payment_and_activate_enrollment"("p_idempotency_key" "text", "p_processor_event_id" "text", "p_processor_transaction_id" "text", "p_processor_status" "text", "p_processor_response_code" "text", "p_processor_response_message" "text", "p_raw_callback" "jsonb") TO "service_role";


















GRANT SELECT,INSERT,UPDATE ON TABLE "public"."acceptance_matrix" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."action_queue" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."audit_log" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."checkout_policy_acceptances" TO "service_role";
GRANT SELECT ON TABLE "public"."checkout_policy_acceptances" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."collection_paths" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."commercial_policy_versions" TO "service_role";
GRANT SELECT ON TABLE "public"."commercial_policy_versions" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."contacts" TO "service_role";
GRANT SELECT ON TABLE "public"."contacts" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."context_chunks" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."coreflow_handoffs" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."coreflow_step_actions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."coreflow_steps" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."coreflow_template_versions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."coreflow_templates" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."customer_artifact_deliveries" TO "service_role";
GRANT SELECT ON TABLE "public"."customer_artifact_deliveries" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."dashboard_metrics" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."debug_log" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."diagnostic_path_rules" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."diagnostic_routing" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."dope_content_runs" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."dope_optimal_profiles" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."dope_profile_matches" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."dope_profile_sets" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."gemini_runs" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."intake_submissions" TO "service_role";
GRANT SELECT ON TABLE "public"."intake_submissions" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."knowledge_items" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."organization_memberships" TO "service_role";
GRANT SELECT ON TABLE "public"."organization_memberships" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."organizations" TO "service_role";
GRANT SELECT ON TABLE "public"."organizations" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."payment_processor_configurations" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."payment_transactions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."pilot_log" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_approval_decisions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_approval_requests" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_approval_states" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_artifact_links" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_artifact_versions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_artifacts" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_automation_actions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_automation_events" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_automation_executions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_automation_invocations" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_automation_retry_policies" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_automation_rules" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_automation_work_queue" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_environments" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_operator_actions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_roles" TO "service_role";
GRANT SELECT ON TABLE "public"."platform_roles" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_user_profiles" TO "service_role";
GRANT SELECT ON TABLE "public"."platform_user_profiles" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_workflow_states" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_workflow_status_mappings" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."platform_workflow_transitions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."program_enrollments" TO "service_role";
GRANT SELECT ON TABLE "public"."program_enrollments" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."qa_test_log" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."readiness_snapshots" TO "service_role";
GRANT SELECT ON TABLE "public"."readiness_snapshots" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."reference_import_batches" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."release_log" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."review_queue" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."rubric_dimensions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."rubric_scores" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."rubrics" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."services" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."source_documents" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."tub_entry_packets" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."tub_questions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."tub_sections" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."tub_template_versions" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."tub_templates" TO "service_role";



GRANT SELECT ON TABLE "public"."v_organization_membership_lookup" TO "service_role";
GRANT SELECT ON TABLE "public"."v_organization_membership_lookup" TO "authenticated";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."v_payment_operations_exceptions" TO "service_role";



GRANT SELECT ON TABLE "public"."v_platform_approval_decision_lookup" TO "service_role";



GRANT SELECT ON TABLE "public"."v_platform_approval_request_lookup" TO "service_role";



GRANT SELECT,INSERT,UPDATE ON TABLE "public"."v_platform_artifact_lookup" TO "service_role";



GRANT SELECT ON TABLE "public"."v_platform_automation_invocation_operations" TO "service_role";



GRANT SELECT ON TABLE "public"."v_platform_operator_action_lookup" TO "service_role";



GRANT SELECT ON TABLE "public"."v_platform_user_profile_lookup" TO "service_role";
GRANT SELECT ON TABLE "public"."v_platform_user_profile_lookup" TO "authenticated";



GRANT SELECT ON TABLE "public"."v_platform_workflow_status_normalized" TO "service_role";



GRANT SELECT ON TABLE "public"."v_platform_workflow_transition_lookup" TO "service_role";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT SELECT,INSERT,UPDATE ON TABLES TO "service_role";































