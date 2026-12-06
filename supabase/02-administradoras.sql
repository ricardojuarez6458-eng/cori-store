

insert into public.admins (user_id, email)
select id, email from auth.users
where lower(email) in (
  lower('irisvenecia@hotmail.com'),
  lower('ricardoemiliojuarez@gmail.com')
)
on conflict (user_id) do update set email = excluded.email;

-- Revisa quién tiene acceso:
select email from public.admins order by email;

-- Para quitarle el acceso a alguien:
-- delete from public.admins where lower(email) = lower('correo@ejemplo.com');
