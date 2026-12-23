-- The WhatsApp payment page needs only the hotel's Flutterwave PUBLIC key (run after 076; safe to re-run).
--
-- A payment link made through Flutterwave's API needs the hotel's secret key, which Flutterwave shows only once. The popup that the hotel's own
-- website uses needs only the public key, which is written in web pages by design. So when a hotel has a public key stored here, the chat
-- sends the guest to Alejo's payment page (website/pay), which opens that popup with the order's reference and amount. The payment is
-- still proved the same way as every other one: Flutterwave's webhook, signed with the hotel's secret hash, and wa_order_complete refuses
-- an amount below the order's. A hotel with a secret key and no public key keeps the API link.
alter table hotel_secrets add column if not exists flutterwave_public_key text;       -- FLWPUBK_TEST-... or FLWPUBK-... (public, but kept with the other keys)
