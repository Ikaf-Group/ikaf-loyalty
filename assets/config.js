// Public settings only. The publishable key is meant to be in the browser:
// every table is locked by Row Level Security and all writes go through checked functions.
window.LOYALTY = {
  url: 'https://drhtsnkvbbfsanjqwrrw.supabase.co',
  key: 'sb_publishable_93hSZPzfER86OTwn5MFbMw_VLxFmTTF',
  company: 'ADLAST',
  brand: 'ادلاست', welcome: 100, holdDays: 14,
  // public half of the web push key (the private half stays on the server)
  vapid: 'BI3C2dlVUoyGw5UuBsJvmJn7wt7DICVLEMMlpPjdnj8wkM45BJj12esTHdqfOLl5L8THB1KOgBrwP80E-WDEU_k'
};
