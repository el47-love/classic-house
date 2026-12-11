import { adminClient, requireUser, send } from './_lib/supabase.js';

const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

async function ownedEditableRelease(db, albumId, artistId) {
  const { data, error } = await db
    .from('albums')
    .select('id, artist_id, release_type, status, cover_path')
    .eq('id', albumId)
    .eq('artist_id', artistId)
    .maybeSingle();

  if (error) throw new Error(error.message);
  if (!data) throw new Error('Release not found');

  if (!['draft', 'changes_requested'].includes(data.status)) {
    throw new Error('This release can no longer be edited.');
  }

  return data;
}

export default async function handler(req, res) {
  if (!['GET', 'POST', 'PATCH'].includes(req.method)) {
    res.setHeader('Allow', 'GET, POST, PATCH');
    return send(res, 405, { error: 'Method not allowed.' });
  }

  try {
    const db = adminClient();
    const auth = await requireUser(req, db);

    if (auth.error) {
      return send(res, auth.status, { error: auth.error });
    }

    const artistId = auth.user.id;

    if (req.method === 'GET') {
      const { data: releases, error: releaseError } = await db
        .from('albums')
        .select(`
          id, title, description, cover_path, release_date,
          release_type, status, created_at,
          album_tracks (
            id, song_id, track_number,
            songs (
              id, title, artist, genre, status,
              payment_status, review_status, removed_at
            )
          ),
          release_payments (
            id, amount, currency, status,
            transaction_reference, created_at
          )
        `)
        .eq('artist_id', artistId)
        .order('created_at', { ascending: false });

      if (releaseError) {
        return send(res, 500, { error: releaseError.message });
      }

      const { data: songs, error: songsError } = await db
        .from('songs')
        .select('id, title, artist, genre')
        .eq('artist_id', artistId)
        .eq('status', 'published')
        .eq('review_status', 'published')
        .eq('payment_status', 'paid')
        .is('removed_at', null)
        .is('release_album_id', null)
        .order('created_at', { ascending: false });

      if (songsError) {
        return send(res, 500, { error: songsError.message });
      }

      return send(res, 200, {
        releases: releases || [],
        eligible_songs: songs || []
      });
    }

    if (req.method === 'POST') {
      const body = req.body || {};

      if (body.action === 'resubmit' || body.album_id) {
        const albumId = body.album_id;

        if (typeof albumId !== 'string' || !uuidPattern.test(albumId)) {
          return send(res, 400, { error: 'A valid release ID is required.' });
        }

        const { data, error } = await db.rpc(
          'submit_album_release_for_review',
          {
            p_album_id: albumId,
            p_artist_id: artistId
          }
        );

        if (error) {
          return send(res, error.code === 'P0001' ? 409 : 500, {
            error: error.message || 'Could not resubmit release.'
          });
        }

        return send(res, 200, {
          message: 'Release resubmitted for review. Your original payment remains confirmed. No new payment is required.',
          result: data
        });
      }

      if (body.action !== 'create') {
        return send(res, 400, { error: 'Invalid release action.' });
      }

      const title = typeof body.title === 'string' ? body.title.trim() : '';
      const releaseType = body.release_type;

      if (!title || title.length > 150) {
        return send(res, 400, {
          error: 'Release title must be between 1 and 150 characters.'
        });
      }

      if (!['album', 'ep'].includes(releaseType)) {
        return send(res, 400, { error: 'Choose album or EP.' });
      }

      const description = typeof body.description === 'string'
        ? body.description.trim()
        : '';

      if (description.length > 2000) {
        return send(res, 400, { error: 'Description is too long.' });
      }

      const coverPath = typeof body.cover_path === 'string' ? body.cover_path : '';
      const safeCoverPath = new RegExp(`^${artistId}/covers/[A-Za-z0-9._-]+$`);
      if (!safeCoverPath.test(coverPath) || coverPath.includes('..') || coverPath.includes(String.fromCharCode(92))) {
        return send(res, 400, { error: 'Upload a valid release cover photo before creating the release.' });
      }

      const { data, error } = await db
        .from('albums')
        .insert({
          artist_id: artistId,
          title,
          release_type: releaseType,
          description: description || null,
          cover_path: coverPath,
          status: 'draft'
        })
        .select('id, title, release_type, status')
        .single();

      if (error) {
        return send(res, 500, { error: error.message });
      }

      return send(res, 201, {
        message: 'Your release draft has been created.',
        release: data
      });
    }

    if (req.method === 'PATCH') {
      const body = req.body || {};
      const { action, album_id: albumId } = body;

      if (typeof albumId !== 'string' || !uuidPattern.test(albumId)) {
        return send(res, 400, { error: 'A valid release ID is required.' });
      }

      let album;

      try {
        album = await ownedEditableRelease(db, albumId, artistId);
      } catch (error) {
        return send(res, error.message === 'Release not found' ? 404 : 409, {
          error: error.message
        });
      }


      if (action === 'upload_track') {
        const title = typeof body.title === 'string' ? body.title.trim() : '';
        const genre = typeof body.genre === 'string' ? body.genre.trim() : '';
        const producer = typeof body.producer === 'string' ? body.producer.trim() : '';
        const description = typeof body.description === 'string' ? body.description.trim() : '';
        const audioPath = body.audio_path;
        const originalPath = body.original_audio_path;

        if (!title || title.length > 150) {
          return send(res, 400, { error: 'Track title must be between 1 and 150 characters.' });
        }
        if (!genre || genre.length > 80) {
          return send(res, 400, { error: 'Enter a valid track genre.' });
        }
        if (producer.length > 100 || description.length > 1000) {
          return send(res, 400, { error: 'Producer or description is too long.' });
        }
        if (body.rights_confirmed !== true) {
          return send(res, 400, { error: 'You must confirm that you own or have permission to upload this music.' });
        }

        const validStoragePath = (value, folder) =>
          typeof value === 'string' &&
          value.length <= 500 &&
          value.startsWith(`${artistId}/${folder}/`) &&
          /^[a-zA-Z0-9._-]+\.mp3$/i.test(value.slice(`${artistId}/${folder}/`.length)) &&
          !value.includes('..') &&
          !value.includes('\\');

        if (!validStoragePath(audioPath, 'watermarked') ||
            !validStoragePath(originalPath, 'originals')) {
          return send(res, 400, { error: 'Invalid audio storage path.' });
        }

        if (!album.cover_path) {
          return send(res, 409, { error: 'Add a cover image to this release before uploading tracks.' });
        }

        const { data: profile, error: profileError } = await db
          .from('profiles')
          .select('artist_name, country')
          .eq('id', artistId)
          .maybeSingle();

        if (profileError) return send(res, 500, { error: profileError.message });
        if (!profile?.artist_name || !profile?.country) {
          return send(res, 409, { error: 'Complete your artist name and country in your artist profile before uploading.' });
        }

        let paymentStatus = 'unpaid';
        let songStatus = 'pending_payment';
        let reviewStatus = 'pending_payment';

        if (album.status === 'changes_requested') {
          const expectedAmount = album.release_type === 'ep' ? 150 : 500;
          const { data: payment, error: paymentError } = await db
            .from('release_payments')
            .select('id')
            .eq('album_id', album.id)
            .eq('amount', expectedAmount)
            .eq('status', 'confirmed')
            .limit(1)
            .maybeSingle();

          if (paymentError) return send(res, 500, { error: paymentError.message });
          if (!payment) {
            return send(res, 409, { error: 'The release payment must be confirmed before adding tracks to a release that needs changes.' });
          }

          paymentStatus = 'paid';
          songStatus = 'changes_requested';
          reviewStatus = 'changes_requested';
        }

        const { data: lastTrack, error: lastTrackError } = await db
          .from('album_tracks')
          .select('track_number')
          .eq('album_id', album.id)
          .order('track_number', { ascending: false })
          .limit(1);

        if (lastTrackError) return send(res, 500, { error: lastTrackError.message });
        const nextNumber = (lastTrack?.[0]?.track_number || 0) + 1;

        const { data: song, error: songError } = await db
          .from('songs')
          .insert({
            user_id: artistId,
            artist_id: artistId,
            title,
            artist: profile.artist_name,
            artist_name: profile.artist_name,
            artist_country: profile.country,
            genre,
            producer: producer || null,
            description: description || null,
            audio_path: audioPath,
            original_audio_path: originalPath,
            cover_path: album.cover_path,
            rights_confirmed: true,
            release_album_id: album.id,
            payment_status: paymentStatus,
            status: songStatus,
            review_status: reviewStatus
          })
          .select('id, title, genre, status, payment_status')
          .single();

        if (songError) {
          await db.storage.from('music').remove([audioPath, originalPath]);
          return send(res, 500, { error: songError.message });
        }

        const { data: track, error: trackError } = await db
          .from('album_tracks')
          .insert({
            album_id: album.id,
            song_id: song.id,
            track_number: nextNumber
          })
          .select('id, album_id, song_id, track_number')
          .single();

        if (trackError) {
          await db.from('songs').delete().eq('id', song.id).eq('artist_id', artistId);
          await db.storage.from('music').remove([audioPath, originalPath]);
          return send(res, trackError.code === '23505' ? 409 : 500, {
            error: trackError.code === '23505'
              ? 'The track number conflicts. Please try again.'
              : trackError.message
          });
        }

        return send(res, 201, {
          message: album.status === 'changes_requested'
            ? 'Track uploaded to your release. It will be included when you resubmit.'
            : 'Track uploaded to your release. Submit the release payment report when you are ready.',
          track,
          song
        });
      }

      if (action === 'update') {
        const updates = {};

        if (body.title !== undefined) {
          if (typeof body.title !== 'string' || !body.title.trim() || body.title.trim().length > 150) {
            return send(res, 400, { error: 'Enter a release title of 1–150 characters.' });
          }
          updates.title = body.title.trim();
        }

        if (body.description !== undefined) {
          if (typeof body.description !== 'string' || body.description.length > 2000) {
            return send(res, 400, { error: 'Description must be 2000 characters or fewer.' });
          }
          updates.description = body.description.trim() || null;
        }

        if (body.release_date !== undefined) {
          if (body.release_date !== null &&
              (typeof body.release_date !== 'string' ||
               !/^\d{4}-\d{2}-\d{2}$/.test(body.release_date))) {
            return send(res, 400, { error: 'Enter a valid release date.' });
          }
          updates.release_date = body.release_date;
        }

        if (!Object.keys(updates).length) {
          return send(res, 400, { error: 'No release changes supplied.' });
        }

        const { data, error } = await db
          .from('albums')
          .update(updates)
          .eq('id', album.id)
          .eq('artist_id', artistId)
          .in('status', ['draft', 'changes_requested'])
          .select('id, title, description, release_date, status')
          .maybeSingle();

        if (error) return send(res, 500, { error: error.message });
        if (!data) return send(res, 409, { error: 'Release could not be updated.' });

        return send(res, 200, {
          message: 'Release details updated.',
          release: data
        });
      }

      if (action === 'add_track' || action === 'remove_track') {
        const { data: currentRelease, error: currentReleaseError } = await db
          .from('albums')
          .select('id')
          .eq('id', albumId)
          .eq('artist_id', artistId)
          .in('status', ['draft', 'changes_requested'])
          .maybeSingle();

        if (currentReleaseError) {
          return send(res, 500, { error: currentReleaseError.message });
        }
        if (!currentRelease) {
          return send(res, 409, { error: 'This release is no longer editable.' });
        }
      }

      if (action === 'add_track') {
        const songId = body.song_id;

        if (typeof songId !== 'string' || !uuidPattern.test(songId)) {
          return send(res, 400, { error: 'A valid song ID is required.' });
        }

        const { data: song, error: songError } = await db
          .from('songs')
          .select('id')
          .eq('id', songId)
          .eq('artist_id', artistId)
          .eq('status', 'published')
          .eq('review_status', 'published')
          .eq('payment_status', 'paid')
          .is('removed_at', null)
          .is('release_album_id', null)
          .maybeSingle();

        if (songError) return send(res, 500, { error: songError.message });
        if (!song) {
          return send(res, 409, {
            error: 'Only your own published, paid and active songs can be added.'
          });
        }

        const { data: existing, error: tracksError } = await db
          .from('album_tracks')
          .select('track_number')
          .eq('album_id', albumId)
          .order('track_number', { ascending: false })
          .limit(1);

        if (tracksError) return send(res, 500, { error: tracksError.message });

        const nextNumber = (existing?.[0]?.track_number || 0) + 1;

        const { data: track, error: insertError } = await db
          .from('album_tracks')
          .insert({
            album_id: albumId,
            song_id: songId,
            track_number: nextNumber
          })
          .select('id, album_id, song_id, track_number')
          .single();

        if (insertError) {
          return send(res, insertError.code === '23505' ? 409 : 500, {
            error: insertError.code === '23505'
              ? 'This song is already in the release or the track number conflicts.'
              : insertError.message
          });
        }

        return send(res, 201, {
          message: 'Song added to release.',
          track
        });
      }

      if (action === 'remove_track') {
        const trackId = body.track_id;

        if (typeof trackId !== 'string' || !uuidPattern.test(trackId)) {
          return send(res, 400, { error: 'A valid track ID is required.' });
        }

        const { data: removed, error } = await db
          .from('album_tracks')
          .delete()
          .eq('id', trackId)
          .eq('album_id', albumId)
          .select('id')
          .maybeSingle();

        if (error) return send(res, 500, { error: error.message });
        if (!removed) return send(res, 404, { error: 'Track not found.' });

        return send(res, 200, { message: 'Track removed from release.' });
      }

      return send(res, 400, { error: 'Invalid release action.' });
    }
  } catch (error) {
    return send(res, 500, {
      error: error.message || 'Server error.'
    });
  }
}
