import { adminClient, requireUser, send } from './_lib/supabase.js';

export default async function handler(req, res) {
  if (req.method !== 'POST') {
    res.setHeader('Allow', 'POST');
    return send(res, 405, { error: 'Method not allowed' });
  }

  try {
    const db = adminClient();
    const auth = await requireUser(req, db);

    if (auth.error) {
      return send(res, auth.status, { error: auth.error });
    }

    const { album_id, transaction_reference } = req.body || {};

    if (!album_id) {
      return send(res, 400, { error: 'album_id is required' });
    }

    if (
      transaction_reference !== undefined &&
      transaction_reference !== null &&
      (typeof transaction_reference !== 'string' ||
       transaction_reference.trim().length > 100)
    ) {
      return send(res, 400, {
        error: 'Transaction reference must be 100 characters or fewer.'
      });
    }

    const { data: album, error: lookupError } = await db
      .from('albums')
      .select('id,artist_id,release_type,status')
      .eq('id', album_id)
      .single();

    if (lookupError || !album || album.artist_id !== auth.user.id) {
      return send(res, 404, { error: 'Release not found' });
    }

    if (album.status !== 'draft') {
      return send(res, 409, {
        error: 'This release cannot accept a payment report in its current status.'
      });
    }

    const amount = album.release_type === 'ep'
      ? 150
      : album.release_type === 'album'
        ? 500
        : null;

    if (!amount) {
      return send(res, 400, { error: 'Invalid release type.' });
    }

    const { data: payment, error: paymentError } = await db
      .from('release_payments')
      .insert({
        album_id: album.id,
        artist_id: auth.user.id,
        user_id: auth.user.id,
        amount,
        currency: 'ZMW',
        payment_method: 'Airtel Money',
        payment_number: '0779 885 869',
        transaction_reference: transaction_reference?.trim() || null,
        status: 'awaiting_verification'
      })
      .select('id')
      .single();

    if (paymentError) {
      if (paymentError.code === '23505') {
        return send(res, 409, {
          error: 'A payment report for this release is already awaiting verification or has been confirmed.'
        });
      }

      return send(res, 500, { error: paymentError.message });
    }

    const { data: updatedAlbum, error: updateError } = await db
      .from('albums')
      .update({ status: 'pending_payment' })
      .eq('id', album.id)
      .eq('artist_id', auth.user.id)
      .eq('status', album.status)
      .select('id')
      .maybeSingle();

        if (updateError || !updatedAlbum) {
      const { error: cleanupError } = await db
        .from('release_payments')
        .delete()
        .eq('id', payment.id);

      if (cleanupError) {
        console.error('Release payment cleanup failed:', cleanupError);
        return send(res, 500, {
          error: 'Payment report could not be completed. Please contact support.'
        });
      }

      return send(res, 409, {
        error: 'The release status changed. Please refresh and try again.'
      });
    }

    return send(res, 200, {
      message: 'Your release payment report has been submitted. We will verify your Airtel Money payment after receiving your WhatsApp screenshot. Your release is not yet approved or published.',
      payment_id: payment.id,
      amount,
      currency: 'ZMW',
      payment_number: '0779 885 869',
      status: 'awaiting_verification'
    });
  } catch (e) {
    return send(res, 500, {
      error: e.message || 'Server error'
    });
  }
}
