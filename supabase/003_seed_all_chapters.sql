-- Load every TNT chapter and member (Gayle's official list, 12/10/26; companies from Davin's Notion CRM).
-- Safe to re-run: existing chapters keep their PIN, existing members are not duplicated.
-- The last result lists the VP PIN for each NEW chapter. Save them in LastPass.

create temp table _pins (chapter text, code text, pin text);

do $$
declare ch record; v_pin text;
begin
  for ch in select * from (values
    ('originals',    'TNT Originals',    2),
    ('generators',   'TNT Generators',   2),
    ('legends',      'TNT Legends',      2),
    ('harvesters',   'TNT Harvesters',   3),
    ('trailblazers', 'TNT Trailblazers', 3),
    ('producers',    'TNT Producers',    1),
    ('waymakers',    'TNT Waymakers',    4),
    ('directors',    'TNT Directors',    4)
  ) as t(slug, name, day) loop
    if exists (select 1 from public.chapters where slug = ch.slug) then
      update public.chapters set name = ch.name, meeting_weekday = ch.day where slug = ch.slug;
    else
      v_pin := lpad(floor(random() * 1000000)::int::text, 6, '0');
      insert into public.chapters (slug, name, meeting_weekday, pin_hash)
      values (ch.slug, ch.name, ch.day, extensions.crypt(v_pin, extensions.gen_salt('bf')));
      insert into _pins values (ch.name, ch.slug, v_pin);
    end if;
  end loop;
end $$;

insert into public.members (chapter_id, name, company)
select c.id, m.name, nullif(m.company, '')
from (values
  ('originals','Brisco Woods','United Real Estate Solutions (Concierge Realtors)'),
  ('originals','Heather Whitt','Simply Travel With Ease'),
  ('originals','Holly Gibson','Imaginative Graphic Design'),
  ('originals','Alison Pruitt','HealthMarkets Insurance Agency'),
  ('originals','John Bunt',''),
  ('originals','Mora Thorn','Hair by Mora'),
  ('originals','Tina Nicosia','Balanced Bookkeeping and Tax'),
  ('originals','Amber Davis','Rescue Roofing'),
  ('originals','Hunter Black','Mortgage Investors Group'),
  ('originals','Paul Rodarmel','Madison Insurance Group'),
  ('originals','Brittany Rohrer','Family Chiropractic'),
  ('originals','English Esway',''),
  ('originals','Brandon Gomez','Disconnected Electrical Services LLC'),
  ('originals','Lillian Lim','Iron Impact'),
  ('originals','Kristel Ontimara',''),
  ('generators','Angel Kruger','Prevent Services'),
  ('generators','Josiah Tillett','Next Day Access'),
  ('generators','Stephen Beech','Signature Home Group'),
  ('generators','Nelson Brittain','Stonebridge Advisors Inc.'),
  ('generators','Aja Schiller','Local Handyman Knoxville'),
  ('generators','Jamie Moore','Meridian Insurance'),
  ('generators','Bill Davenport','58 Foundations & Waterproofing'),
  ('generators','Jamie Rice','Fifth Third Bank'),
  ('harvesters','Jon Walz','Best Choice Inspections'),
  ('harvesters','Nick Akins','Rhythm Collective'),
  ('harvesters','Dylan Albright','Falcon Roofing'),
  ('harvesters','Vivienne Rolfe','Rolfe Realty Group of Greater Impact Realty'),
  ('harvesters','Nash Matthews','MEL Realty Repairs'),
  ('harvesters','Sheri Leonard','Citizens Bank'),
  ('harvesters','Erica Anderson','Chronically Healthy'),
  ('harvesters','Alex Buie','Buie''s Heating and Air'),
  ('harvesters','Sal Sanchez','Kaizen Painting LLC'),
  ('harvesters','Gary Seymour','New York Life'),
  ('harvesters','Mark Pitman','Paramount Title Services'),
  ('producers','Bobbi Truax','Primerica Financial Services'),
  ('producers','Whitney Hawkins','Housemaster Home Inspections'),
  ('producers','Melissa Boggs','Housemaster Home Inspections'),
  ('producers','Kailey Turner','Falcon Roofing'),
  ('producers','Chris Livingston','Drip Dry Restoration LLC'),
  ('producers','Michael Goedicke','Easy Buzz It - Pest and Termite'),
  ('producers','Nishawn Wright','Envoy Mortgage'),
  ('producers','Robert DeBinder','Valley Creek Insurance Group'),
  ('producers','Sierra Uden',''),
  ('waymakers','Cortney Kennedy','Wellness Has Roots'),
  ('waymakers','Stevie Beech','Natural Alternatives Salon and Spa'),
  ('waymakers','Bob Labout','Ameriprise Financial'),
  ('waymakers','Ethan Dwyer','A&L Heating and Air'),
  ('waymakers','Jason Bowers','Pixelized Designs'),
  ('waymakers','Brandon Phillips','Cutco Closing Gifts and Consulting'),
  ('waymakers','Katie Eastman','Success Mortgage'),
  ('waymakers','Jason Breland','State Farm'),
  ('waymakers','Bill Weier','Foothills Garage Door Service LLC'),
  ('waymakers','Debbie Vickery','Regions Bank'),
  ('waymakers','Matt Beech','Wallace Real Estate | Beech Signature Homes'),
  ('waymakers','Kristi Stringfield','The Roof Resource of East Tennessee'),
  ('waymakers','Kevin Beard','EcoView Windows and Doors'),
  ('waymakers','Kim Beard',''),
  ('legends','Marty Ward','Farmer''s Insurance - The Martin Ward Agency'),
  ('legends','Aaron Carpenter','Red White & Clean'),
  ('legends','Clay McCoy',''),
  ('legends','James Ambagis','True Comfort Heat and Air LLC'),
  ('legends','Steven Lee','Rapid Response Plumbing'),
  ('legends','Don Rolfe','Greater Impact Realty'),
  ('directors','Rocky Bowyer','Aire Serv'),
  ('directors','Jaron Dishner','Hometown Restoration Group'),
  ('directors','Karen Russell','Shelter Insurance'),
  ('directors','Naile Gibson','Popportunity Events'),
  ('directors','Jasmine Allmon','Allmon Artistry'),
  ('directors','RJ Duncan','InsureFit RM'),
  ('directors','Andrew Ellis','U Brew Coffee Co'),
  ('directors','Jesse Cornett','Hometown Restoration Group'),
  ('directors','Max Archey','Keystone Mortgage'),
  ('directors','Javon Crane','Northwestern Mutual / Crane Financial'),
  ('directors','Danny Downs','McLain''s Painting')
) as m(slug, name, company)
join public.chapters c on c.slug = m.slug
where not exists (select 1 from public.members x where x.chapter_id = c.id and lower(x.name) = lower(m.name));

update public.members set company = 'All Star Heating and Air'
where name = 'Tyler Newman' and company is null
  and chapter_id = (select id from public.chapters where slug = 'trailblazers');

insert into _pins
select 'TOTAL active members', '', count(*)::text from public.members where active;

select * from _pins order by (chapter = 'TOTAL active members'), chapter;
