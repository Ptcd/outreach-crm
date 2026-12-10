set lock_timeout = '3s';

-- The seller website's own number, (414) 251-1115 (Colin 2026-12-10, "Yes, buy it"). wicashhomebuyers.com showed the
-- seller line 999-6513, which sends about 1,800 cold texts a month and is in the dialing pool, so the site and its
-- listings get a number that only takes calls and texts in.
--   * reply_numbers: the reply agent reads the texts sent to it, like every seller line.
--   * NOT in call_lines: card_call_line only picks a number whose call_lines.dial is on, so no card is ever called from
--     it; pm-phone marks it inbound only (WEB_LINES) and never shows it on an outgoing call.
--   * NOT in CAMPAIGN_OPENER_FROM: no first text goes out from it.
update public.campaign_control
   set reply_numbers = reply_numbers || array['+14142511115']::text[]
 where id = 1 and not ('+14142511115' = any (reply_numbers));
