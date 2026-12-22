-- =============================================================================
--  DEPARTAMENTOS ADICIONALES PARA UNA JEFATURA                     (versión 3.23)
--
--  Supabase → SQL Editor → pegar este archivo → Run. Se puede ejecutar más de
--  una vez. También está incorporado en `esquema.sql`.
--
--  Permite que una jefatura vea, apruebe, observe y reabra las actividades de
--  otros departamentos además del suyo. No elimina ni cambia a ninguna persona
--  de la nómina: solo agrega una columna, vacía para todos.
--
--  Para asignarle un departamento adicional a alguien, ver el final del archivo.
-- =============================================================================

begin;

-- --- 1. Columnas nuevas, vacías para todos ----------------------------------------

-- Departamentos adicionales que una JEFATURA ve y revisa además del suyo
-- (versión 3.23). La persona sigue perteneciendo a uno solo, `departamento`: de
-- ahí salen su sección Identificación y la numeración de sus actividades.
alter table public.perfiles add column if not exists departamentos_extra text[] not null default '{}'::text[];

-- Ver el comentario de la misma columna en `perfiles` (versión 3.23).
alter table public.usuarios_autorizados add column if not exists departamentos_extra text[] not null default '{}'::text[];


-- --- 2. Departamentos a cargo ------------------------------------------------------

-- Su departamento y los adicionales que tenga asignados (versión 3.23). Es lo que
-- una jefatura puede ver y revisar.
create or replace function privado.mis_departamentos()
returns text[] language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select array_remove(array_append(p.departamentos_extra, p.departamento), null)
       from public.perfiles p where p.id = auth.uid()),
    '{}'::text[]
  );
$$;

grant execute on function privado.mis_departamentos() to anon, authenticated;


-- --- 3. Reglas de lectura ----------------------------------------------------------

alter policy "leer actividades" on public.actividades
  using (
    propietario = (select auth.uid())
    or (select privado.ve_todo())
    or ((select privado.mi_rol()) = 'jefatura' and departamento = any ((select privado.mis_departamentos())::text[]))
  );

alter policy "ver mi perfil" on public.perfiles
  using (
    id = (select auth.uid())
    or (select privado.ve_todo())
    or ((select privado.mi_rol()) = 'jefatura' and departamento = any ((select privado.mis_departamentos())::text[]))
  );


-- --- 4. Alta de personas: toma los adicionales desde la nómina --------------------

create or replace function privado.crear_perfil()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  autorizado public.usuarios_autorizados%rowtype;
  v_roles    text[];
begin
  select * into autorizado
    from public.usuarios_autorizados
   where lower(correo) = lower(new.email);

  v_roles := coalesce(autorizado.roles, array['equipo']::text[]);

  insert into public.perfiles (id, correo, nombre, departamento, departamentos_extra, roles, rol_activo)
  values (
    new.id,
    new.email,
    -- Si está en la nómina se usa su nombre oficial; si no, se deduce del correo.
    coalesce(nullif(autorizado.nombre, ''), privado.nombre_desde_correo(new.email)),
    nullif(autorizado.departamento, ''),
    coalesce(autorizado.departamentos_extra, '{}'::text[]),
    v_roles,
    v_roles[1]
  )
  on conflict (id) do nothing;

  return new;
end;
$$;


-- --- 5. Nadie se asigna departamentos adicionales desde el navegador --------------

create or replace function privado.proteger_perfil()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_activo text;
begin
  -- --- Protección frente al navegador ---------------------------------------
  -- auth.uid() es NULL cuando la sentencia viene del editor SQL de Supabase o
  -- de la clave de servicio. En ese caso quien manda es el administrador y no
  -- se restringe nada: es la vía por la que se asignan los perfiles.
  if tg_op = 'UPDATE' and auth.uid() is not null then

    -- Se mira el perfil ACTIVO, no los que la persona podría usar: quien tiene
    -- Control de Gestión pero está usando Observador no administra nada
    -- mientras dure ese modo. Es lo que hace del selector una restricción real.
    select case
             when p.rol_activo is not null and p.rol_activo = any (p.roles) then p.rol_activo
             else p.roles[1]
           end
      into v_activo
      from public.perfiles p
     where p.id = auth.uid();

    if coalesce(v_activo, 'equipo') <> 'control_gestion' then
      -- Identidad y lista de perfiles: intocables desde el navegador.
      new.id     := old.id;
      new.correo := old.correo;
      new.roles  := old.roles;
      -- Tampoco los departamentos adicionales: dan acceso a ver y aprobar.
      new.departamentos_extra := old.departamentos_extra;

      -- Perfil activo: se acepta solo si pertenece a la lista asignada. Si no,
      -- se deja el anterior en silencio; el cliente vuelve a leer la fila y
      -- muestra lo que quedó, así que nadie ve un estado que no es real.
      if new.rol_activo is null or not (new.rol_activo = any (old.roles)) then
        new.rol_activo := old.rol_activo;
      end if;
    end if;
  end if;

  -- --- Coherencia, venga de donde venga la sentencia --------------------------
  -- Vale también para el administrador: si le recorta la lista a alguien y su
  -- perfil activo deja de estar en ella, se ajusta al primero de la nueva lista
  -- en lugar de dejar la fila en un estado imposible.
  --
  -- Una lista vacía se corrige al perfil MÍNIMO, nunca a uno amplio: si algo
  -- llega mal, que falle hacia el lado que no concede permisos.
  if new.roles is null or cardinality(new.roles) = 0 then
    new.roles := array['equipo']::text[];
  end if;
  if new.rol_activo is null or not (new.rol_activo = any (new.roles)) then
    new.rol_activo := new.roles[1];
  end if;

  return new;
end;
$$;


-- --- 6. Una decisión no cambia el departamento de la actividad --------------------

create or replace function privado.normalizar_actividad()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_depto text;
  v_rol   text;
begin
  new.actualizada_en := now();

  -- Sin sesión de usuario (editor SQL, clave de servicio, importación masiva)
  -- se respeta lo que envía el administrador.
  if auth.uid() is null then
    return new;
  end if;

  v_rol := privado.mi_rol();

  -- Las políticas de más abajo ya rechazan la escritura de un observador. Esto
  -- es una segunda barrera con un mensaje legible: un rechazo de RLS llega al
  -- navegador como «new row violates row-level security policy», que no le dice
  -- nada a nadie.
  if v_rol = 'observador' then
    raise exception 'El perfil Observador es de solo lectura: no puede crear ni modificar actividades'
      using errcode = 'P0001';
  end if;

  -- Una decisión de la jefatura (aprobar, observar, reabrir) cambia el estado de
  -- una actividad AJENA: el dueño, la fecha de creación y el departamento no se
  -- tocan. Sin esto, al aprobar lo de un departamento adicional la actividad se
  -- mudaría al departamento de la jefatura (versión 3.23).
  if tg_op = 'UPDATE' and coalesce(current_setting('planificacion.decision', true), '') = 'on' then
    new.propietario  := old.propietario;
    new.creada_en    := old.creada_en;
    new.departamento := old.departamento;
    return new;
  end if;

  select departamento into v_depto
    from public.perfiles where id = auth.uid();

  if tg_op = 'INSERT' then
    -- El propietario es siempre quien inserta (salvo Control de Gestión,
    -- que puede cargar en nombre de otro al consolidar).
    if v_rol <> 'control_gestion' then
      new.propietario := auth.uid();
    end if;
  else
    -- En una edición, el propietario y la fecha de creación no se tocan.
    if v_rol <> 'control_gestion' then
      new.propietario := old.propietario;
    end if;
    new.creada_en := old.creada_en;
  end if;

  -- El departamento lo manda el perfil, no el formulario.
  if v_rol <> 'control_gestion' and v_depto is not null and v_depto <> '' then
    new.departamento := v_depto;
    new.datos := jsonb_set(new.datos, '{departamento}', to_jsonb(v_depto), true);
  end if;

  return new;
end;
$$;


-- --- 7. Aprobar, observar y reabrir también en los adicionales --------------------

create or replace function public.decidir_actividades(
  p_ids uuid[], p_decision text, p_observacion text default null
)
returns setof public.actividades
language plpgsql security definer set search_path = '' as $$
declare
  v_rol      text := privado.mi_rol();
  v_deptos   text[] := privado.mis_departamentos();
  v_nombre   text;
  v_destino  text;
  v_antes    text;
  v_obs      text := nullif(trim(coalesce(p_observacion, '')), '');
  r          public.actividades;
begin
  if auth.uid() is null then
    raise exception 'Sesión no iniciada.' using errcode = '42501';
  end if;
  if not privado.aprobacion_activa() then
    raise exception 'El circuito de aprobación está desactivado.' using errcode = 'P0001';
  end if;
  if v_rol not in ('jefatura', 'control_gestion') then
    raise exception 'Solo la jefatura o Control de Gestión pueden aprobar, observar o reabrir actividades.'
      using errcode = '42501';
  end if;
  if p_decision not in ('aprobar', 'observar', 'reabrir') then
    raise exception 'Decisión no válida: %', p_decision using errcode = '22023';
  end if;
  if p_decision = 'observar' and v_obs is null then
    raise exception 'Escribe la observación para el equipo.' using errcode = '22023';
  end if;

  v_destino := case p_decision when 'aprobar' then 'aprobada' when 'observar' then 'observada' else 'borrador' end;
  select nombre into v_nombre from public.perfiles where id = auth.uid();

  perform set_config('planificacion.decision', 'on', true);

  for r in select * from public.actividades where id = any (p_ids) order by id for update loop
    if v_rol = 'jefatura' and not coalesce(r.departamento = any (v_deptos), false) then
      raise exception 'La actividad «%» no es de un departamento a tu cargo.', r.datos ->> 'nombreActividad'
        using errcode = '42501';
    end if;
    v_antes := coalesce(r.datos ->> 'estado', 'borrador');
    if p_decision in ('aprobar', 'observar') and v_antes <> 'revision' and v_rol <> 'control_gestion' then
      raise exception 'La actividad «%» no está enviada a revisión.', r.datos ->> 'nombreActividad'
        using errcode = 'P0001';
    end if;
    if p_decision = 'reabrir' and v_antes <> 'aprobada' then
      raise exception 'La actividad «%» no está aprobada: no hay nada que reabrir.', r.datos ->> 'nombreActividad'
        using errcode = 'P0001';
    end if;

    update public.actividades
       set datos = jsonb_set(
             jsonb_set(datos, '{estado}', to_jsonb(v_destino), true),
             '{revision}',
             privado.anotar_revision(datos -> 'revision', v_destino, v_nombre,
                                     case when p_decision = 'observar' then v_obs end),
             true)
     where id = r.id
     returning * into r;
    return next r;
  end loop;

  perform set_config('planificacion.decision', 'off', true);
end;
$$;

commit;

notify pgrst, 'reload schema';


-- =============================================================================
--  CÓMO ASIGNAR UN DEPARTAMENTO ADICIONAL
--
--  Cambia el correo y el identificador (los de `data/catalogos.json`) y ejecuta
--  las dos sentencias: la primera corrige la nómina; la segunda, la cuenta de
--  quien ya haya entrado alguna vez.
--
--    update public.usuarios_autorizados
--       set departamentos_extra = array['unidad_salud_ocupacional']
--     where correo = 'nombre.apellido@redsalud.gob.cl';
--
--    update public.perfiles
--       set departamentos_extra = array['unidad_salud_ocupacional']
--     where correo = 'nombre.apellido@redsalud.gob.cl';
--
--  Para quitarlo, lo mismo con  departamentos_extra = '{}'.
-- =============================================================================
