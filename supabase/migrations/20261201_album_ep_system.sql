-- Classic House.com: Albums and EPs

CREATE TABLE public.albums (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  artist_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  title text NOT NULL CHECK (length(trim(title)) BETWEEN 1 AND 150),
  description text,
  cover_path text,
  release_date date,
  release_type text NOT NULL DEFAULT 'album'
    CHECK (release_type IN ('album', 'ep')),
  status text NOT NULL DEFAULT 'draft'
    CHECK (status IN ('draft', 'pending_payment', 'pending_review', 'published', 'rejected', 'changes_requested')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.album_tracks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  album_id uuid NOT NULL REFERENCES public.albums(id) ON DELETE CASCADE,
  song_id uuid NOT NULL REFERENCES public.songs(id) ON DELETE CASCADE,
  track_number integer NOT NULL CHECK (track_number > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (album_id, song_id),
  UNIQUE (album_id, track_number)
);

CREATE INDEX albums_artist_id_idx ON public.albums(artist_id);
CREATE INDEX albums_status_idx ON public.albums(status);
CREATE INDEX album_tracks_album_id_idx ON public.album_tracks(album_id);
CREATE INDEX album_tracks_song_id_idx ON public.album_tracks(song_id);

ALTER TABLE public.albums ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.album_tracks ENABLE ROW LEVEL SECURITY;

-- Albums: public can view published releases.
CREATE POLICY "Public view published albums"
ON public.albums FOR SELECT
TO anon, authenticated
USING (status = 'published');

-- Artists can view their own albums; admins can view all.
CREATE POLICY "Artists view own albums"
ON public.albums FOR SELECT
TO authenticated
USING (artist_id = auth.uid() OR public.is_admin());

-- Admins manage all albums.
CREATE POLICY "Admins manage albums"
ON public.albums FOR ALL
TO authenticated
USING (public.is_admin())
WITH CHECK (public.is_admin());

-- Artists can create drafts or submit albums for review.
CREATE POLICY "Artists create own albums"
ON public.albums FOR INSERT
TO authenticated
WITH CHECK (
  artist_id = auth.uid()
  AND status = 'draft'
);

-- Artists can edit their own albums before publication.
CREATE POLICY "Artists update own unpublished albums"
ON public.albums FOR UPDATE
TO authenticated
USING (
  artist_id = auth.uid()
  AND status IN ('draft', 'changes_requested')
)
WITH CHECK (
  artist_id = auth.uid()
  AND status IN ('draft', 'changes_requested')
);

CREATE POLICY "Artists delete own draft albums"
ON public.albums FOR DELETE
TO authenticated
USING (artist_id = auth.uid() AND status = 'draft');

-- Public can view tracks only when both the release and song are published.
CREATE POLICY "Public view published album tracks"
ON public.album_tracks FOR SELECT
TO anon, authenticated
USING (
  EXISTS (
    SELECT 1
    FROM public.albums a
    JOIN public.songs s ON s.id = album_tracks.song_id
    WHERE a.id = album_tracks.album_id
      AND a.status = 'published'
      AND s.artist_id = a.artist_id
      AND s.status = 'published'
      AND s.review_status = 'published'
      AND s.payment_status = 'paid'
      AND s.removed_at IS NULL
  )
);

-- Artists and admins can view their own album tracks.
CREATE POLICY "Artists view own album tracks"
ON public.album_tracks FOR SELECT
TO authenticated
USING (
  public.is_admin()
  OR EXISTS (
    SELECT 1 FROM public.albums a
    WHERE a.id = album_tracks.album_id
      AND a.artist_id = auth.uid()
  )
);

CREATE POLICY "Admins manage album tracks"
ON public.album_tracks FOR ALL
TO authenticated
USING (public.is_admin())
WITH CHECK (public.is_admin());

-- Artists can add only their own eligible published songs.
CREATE POLICY "Artists add own album tracks"
ON public.album_tracks FOR INSERT
TO authenticated
WITH CHECK (
  EXISTS (
    SELECT 1
    FROM public.albums a
    JOIN public.songs s ON s.id = album_tracks.song_id
    WHERE a.id = album_tracks.album_id
      AND a.artist_id = auth.uid()
      AND a.status IN ('draft', 'changes_requested')
      AND s.artist_id = auth.uid()
      AND s.status = 'published'
      AND s.review_status = 'published'
      AND s.payment_status = 'paid'
      AND s.removed_at IS NULL
  )
);

CREATE POLICY "Artists update own album tracks"
ON public.album_tracks FOR UPDATE
TO authenticated
USING (
  EXISTS (
    SELECT 1 FROM public.albums a
    WHERE a.id = album_tracks.album_id
      AND a.artist_id = auth.uid()
      AND a.status IN ('draft', 'changes_requested')
  )
)
WITH CHECK (
  EXISTS (
    SELECT 1
    FROM public.albums a
    JOIN public.songs s ON s.id = album_tracks.song_id
    WHERE a.id = album_tracks.album_id
      AND a.artist_id = auth.uid()
      AND a.status IN ('draft', 'changes_requested')
      AND s.artist_id = auth.uid()
      AND s.status = 'published'
      AND s.review_status = 'published'
      AND s.payment_status = 'paid'
      AND s.removed_at IS NULL
  )
);

CREATE POLICY "Artists remove own album tracks"
ON public.album_tracks FOR DELETE
TO authenticated
USING (
  EXISTS (
    SELECT 1 FROM public.albums a
    WHERE a.id = album_tracks.album_id
      AND a.artist_id = auth.uid()
      AND a.status IN ('draft', 'changes_requested')
  )
);

-- Automatically update the album modification timestamp.
CREATE OR REPLACE FUNCTION public.set_album_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER albums_updated_at_trigger
BEFORE UPDATE ON public.albums
FOR EACH ROW
EXECUTE FUNCTION public.set_album_updated_at();

-- Separate payment records for albums and EPs.
CREATE TABLE public.release_payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  album_id uuid NOT NULL REFERENCES public.albums(id) ON DELETE CASCADE,
  artist_id uuid NOT NULL REFERENCES public.profiles(id),
  user_id uuid NOT NULL REFERENCES auth.users(id),
  amount numeric(10,2) NOT NULL CHECK (amount IN (150, 500)),
  currency text NOT NULL DEFAULT 'ZMW' CHECK (currency = 'ZMW'),
  payment_method text NOT NULL DEFAULT 'Airtel Money',
  payment_number text NOT NULL,
  transaction_reference text,
  status text NOT NULL DEFAULT 'awaiting_verification'
    CHECK (status IN ('awaiting_verification', 'confirmed', 'rejected')),
  verified_by uuid REFERENCES public.profiles(id),
  verified_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX release_payments_album_id_idx
ON public.release_payments(album_id);

CREATE INDEX release_payments_artist_id_idx
ON public.release_payments(artist_id);

CREATE UNIQUE INDEX release_payments_one_active_or_confirmed_idx
ON public.release_payments(album_id)
WHERE status IN ('awaiting_verification', 'confirmed');

ALTER TABLE public.release_payments ENABLE ROW LEVEL SECURITY;

-- Artists can view their own release payment records.
CREATE POLICY "Artists view own release payments"
ON public.release_payments FOR SELECT
TO authenticated
USING (artist_id = auth.uid());

-- Admins can view and manage all release payments.
CREATE POLICY "Admins manage release payments"
ON public.release_payments FOR ALL
TO authenticated
USING (public.is_admin())
WITH CHECK (public.is_admin());


-- Atomically confirm an album or EP payment and queue the release for review.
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

REVOKE ALL ON FUNCTION public.confirm_release_payment(uuid, uuid)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.confirm_release_payment(uuid, uuid)
TO service_role;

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

  IF p_new_status = 'published' THEN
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
      JOIN public.songs s ON s.id = at.song_id
      WHERE at.album_id = v_album.id
        AND (
          s.artist_id IS DISTINCT FROM v_album.artist_id
          OR s.status IS DISTINCT FROM 'published'
          OR s.review_status IS DISTINCT FROM 'published'
          OR s.payment_status IS DISTINCT FROM 'paid'
          OR s.removed_at IS NOT NULL
        )
    ) THEN
      RAISE EXCEPTION 'All release tracks must be eligible published songs by this artist';
    END IF;
  END IF;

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

REVOKE ALL ON FUNCTION public.review_album_release(uuid, uuid, text)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.review_album_release(uuid, uuid, text)
TO service_role;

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
        OR s.status IS DISTINCT FROM 'published'
        OR s.review_status IS DISTINCT FROM 'published'
        OR s.payment_status IS DISTINCT FROM 'paid'
        OR s.removed_at IS NOT NULL
      )
  ) THEN
    RAISE EXCEPTION 'All release tracks must be eligible published songs by this artist';
  END IF;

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

REVOKE ALL ON FUNCTION public.submit_album_release_for_review(uuid, uuid)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.submit_album_release_for_review(uuid, uuid)
TO service_role;
