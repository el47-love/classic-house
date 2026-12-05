-- Identify songs uploaded directly into an album or EP.
-- These tracks are covered by the release fee, not the standalone K50 fee.

ALTER TABLE public.songs
ADD COLUMN IF NOT EXISTS release_album_id uuid
REFERENCES public.albums(id)
ON DELETE CASCADE;

CREATE INDEX IF NOT EXISTS idx_songs_release_album_id
ON public.songs(release_album_id)
WHERE release_album_id IS NOT NULL;

-- Confirming the release fee also pays for tracks uploaded directly
-- into the album or EP. These tracks do not require the standalone K50 fee.
CREATE OR REPLACE FUNCTION public.confirm_release_payment(
  p_payment_id uuid,
  p_admin_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_payment public.release_payments%ROWTYPE;
  v_album public.albums%ROWTYPE;
BEGIN
  SELECT role INTO v_role
  FROM public.profiles
  WHERE id = p_admin_id;

  IF v_role IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Admin access required';
  END IF;

  SELECT * INTO v_payment
  FROM public.release_payments
  WHERE id = p_payment_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Release payment not found';
  END IF;

  IF v_payment.status <> 'awaiting_verification' THEN
    RAISE EXCEPTION 'Payment is not awaiting verification';
  END IF;

  SELECT * INTO v_album
  FROM public.albums
  WHERE id = v_payment.album_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Release not found';
  END IF;

  IF v_album.artist_id <> v_payment.artist_id THEN
    RAISE EXCEPTION 'Payment and release artist do not match';
  END IF;

  IF v_album.status <> 'pending_payment' THEN
    RAISE EXCEPTION 'Release is not awaiting payment confirmation';
  END IF;

  IF (v_album.release_type = 'ep' AND v_payment.amount <> 150)
     OR (v_album.release_type = 'album' AND v_payment.amount <> 500) THEN
    RAISE EXCEPTION 'Payment amount does not match release type';
  END IF;

  UPDATE public.release_payments
  SET status = 'confirmed',
      verified_by = p_admin_id,
      verified_at = now()
  WHERE id = p_payment_id
    AND status = 'awaiting_verification';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment confirmation failed';
  END IF;

  UPDATE public.songs
  SET payment_status = 'paid',
      status = 'pending_review',
      review_status = 'pending_review'
  WHERE release_album_id = v_album.id
    AND artist_id = v_album.artist_id
    AND status = 'pending_payment'
    AND review_status = 'pending_payment';

  UPDATE public.albums
  SET status = 'pending_review'
  WHERE id = v_album.id
    AND status = 'pending_payment';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Release status update failed';
  END IF;

  RETURN jsonb_build_object(
    'payment_id', p_payment_id,
    'album_id', v_album.id,
    'status', 'confirmed',
    'release_status', 'pending_review',
    'amount', v_payment.amount,
    'currency', v_payment.currency
  );
END;
$$;

-- Review direct-uploaded tracks together with their album or EP.
CREATE OR REPLACE FUNCTION public.review_album_release(
  p_album_id uuid,
  p_admin_id uuid,
  p_new_status text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
  v_album public.albums%ROWTYPE;
BEGIN
  SELECT role INTO v_role
  FROM public.profiles
  WHERE id = p_admin_id;

  IF v_role IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Admin access required';
  END IF;

  IF p_new_status NOT IN ('published', 'changes_requested', 'rejected') THEN
    RAISE EXCEPTION 'Invalid review decision';
  END IF;

  SELECT * INTO v_album
  FROM public.albums
  WHERE id = p_album_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Release not found';
  END IF;

  IF v_album.status <> 'pending_review' THEN
    RAISE EXCEPTION 'Release is not awaiting review';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.release_payments rp
    WHERE rp.album_id = v_album.id
      AND rp.artist_id = v_album.artist_id
      AND rp.status = 'confirmed'
      AND rp.amount = CASE
        WHEN v_album.release_type = 'ep' THEN 150
        WHEN v_album.release_type = 'album' THEN 500
      END
  ) THEN
    RAISE EXCEPTION 'A confirmed matching release payment is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.album_tracks
    WHERE album_id = v_album.id
  ) THEN
    RAISE EXCEPTION 'A release must contain at least one track';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.album_tracks at
    LEFT JOIN public.songs s ON s.id = at.song_id
    WHERE at.album_id = v_album.id
      AND (
        s.id IS NULL
        OR s.artist_id IS DISTINCT FROM v_album.artist_id
        OR s.removed_at IS NOT NULL
        OR (
          s.release_album_id = v_album.id
          AND (
            s.payment_status IS DISTINCT FROM 'paid'
            OR s.status IS DISTINCT FROM 'pending_review'
            OR s.review_status IS DISTINCT FROM 'pending_review'
          )
        )
        OR (
          s.release_album_id IS NULL
          AND (
            s.status IS DISTINCT FROM 'published'
            OR s.review_status IS DISTINCT FROM 'published'
            OR s.payment_status IS DISTINCT FROM 'paid'
          )
        )
        OR (
          s.release_album_id IS NOT NULL
          AND s.release_album_id IS DISTINCT FROM v_album.id
        )
      )
  ) THEN
    RAISE EXCEPTION 'All release tracks must be eligible songs belonging to this artist';
  END IF;

  UPDATE public.songs
  SET status = p_new_status,
      review_status = p_new_status
  WHERE release_album_id = v_album.id
    AND artist_id = v_album.artist_id
    AND payment_status = 'paid'
    AND status = 'pending_review'
    AND review_status = 'pending_review';

  UPDATE public.albums
  SET status = p_new_status
  WHERE id = v_album.id
    AND status = 'pending_review';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Release review update failed';
  END IF;

  RETURN jsonb_build_object(
    'album_id', v_album.id,
    'previous_status', 'pending_review',
    'release_status', p_new_status,
    'payment_required_again', false
  );
END;
$$;

-- Resubmission reuses the already-confirmed release payment.
CREATE OR REPLACE FUNCTION public.submit_album_release_for_review(
  p_album_id uuid,
  p_artist_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_album public.albums%ROWTYPE;
BEGIN
  SELECT * INTO v_album
  FROM public.albums
  WHERE id = p_album_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Release not found';
  END IF;

  IF v_album.artist_id IS DISTINCT FROM p_artist_id THEN
    RAISE EXCEPTION 'You do not own this release';
  END IF;

  IF v_album.status <> 'changes_requested' THEN
    RAISE EXCEPTION 'Only releases returned for changes can be resubmitted';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.release_payments rp
    WHERE rp.album_id = v_album.id
      AND rp.artist_id = v_album.artist_id
      AND rp.status = 'confirmed'
      AND rp.amount = CASE
        WHEN v_album.release_type = 'ep' THEN 150
        WHEN v_album.release_type = 'album' THEN 500
      END
  ) THEN
    RAISE EXCEPTION 'A previously confirmed release payment is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.album_tracks
    WHERE album_id = v_album.id
  ) THEN
    RAISE EXCEPTION 'A release must contain at least one track';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.album_tracks at
    LEFT JOIN public.songs s ON s.id = at.song_id
    WHERE at.album_id = v_album.id
      AND (
        s.id IS NULL
        OR s.artist_id IS DISTINCT FROM v_album.artist_id
        OR s.removed_at IS NOT NULL
        OR (
          s.release_album_id = v_album.id
          AND (
            s.payment_status IS DISTINCT FROM 'paid'
            OR s.status IS DISTINCT FROM 'changes_requested'
            OR s.review_status IS DISTINCT FROM 'changes_requested'
          )
        )
        OR (
          s.release_album_id IS NULL
          AND (
            s.status IS DISTINCT FROM 'published'
            OR s.review_status IS DISTINCT FROM 'published'
            OR s.payment_status IS DISTINCT FROM 'paid'
          )
        )
        OR (
          s.release_album_id IS NOT NULL
          AND s.release_album_id IS DISTINCT FROM v_album.id
        )
      )
  ) THEN
    RAISE EXCEPTION 'All release tracks must be eligible songs belonging to this artist';
  END IF;

  UPDATE public.songs
  SET status = 'pending_review',
      review_status = 'pending_review'
  WHERE release_album_id = v_album.id
    AND artist_id = v_album.artist_id
    AND payment_status = 'paid'
    AND status = 'changes_requested'
    AND review_status = 'changes_requested';

  UPDATE public.albums
  SET status = 'pending_review'
  WHERE id = v_album.id
    AND status = 'changes_requested';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Release resubmission failed';
  END IF;

  RETURN jsonb_build_object(
    'album_id', v_album.id,
    'release_status', 'pending_review',
    'payment_status', 'confirmed',
    'payment_required_again', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.confirm_release_payment(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.review_album_release(uuid, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.submit_album_release_for_review(uuid, uuid) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.confirm_release_payment(uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.review_album_release(uuid, uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.submit_album_release_for_review(uuid, uuid) TO service_role;
