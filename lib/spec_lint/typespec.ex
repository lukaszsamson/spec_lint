defmodule SpecLint.Typespec do
  @moduledoc """
  Internal, unstable compiler translator; not a supported public API.

  Translates typespec ASTs (as returned by <code>Code.Typespec</code>) into the
  compiler's own types (<code>Module.Types.Descr</code>).

  Every translation is `{descr, exact?}`. The lattice cannot express integer
  ranges, sized binaries, charlists as strings and a few other refinements;
  those are widened and flagged inexact. An inexact translation always
  over-approximates the spec, never under-approximates it, so a
  disjointness proven against the translation holds for the real spec.
  """

  import Module.Types.Descr,
    only: [
      atom: 0,
      atom: 1,
      binary: 0,
      boolean: 0,
      closed_map: 1,
      dynamic: 0,
      empty_list: 0,
      empty_map: 0,
      float: 0,
      fun: 0,
      integer: 0,
      list: 1,
      non_empty_list: 1,
      non_empty_list: 2,
      none: 0,
      open_map: 0,
      open_map: 1,
      pid: 0,
      port: 0,
      reference: 0,
      term: 0,
      tuple: 0,
      tuple: 1
    ]

  import SpecLint.Descr

  @depth 8
  @recursive Code.ensure_loaded?(Module.Types.Descr) and
               function_exported?(Module.Types.Descr, :recursive, 1)

  @typedoc "A translated type: the descr and whether it is exact."
  @type translated :: {term(), boolean()}

  @doc """
  Translates one spec clause of `module`: `{:ok, args, return}` with one
  translation per argument and one for the return, or `:error` when the
  clause uses a construct with no sound translation (a constraint other
  than `when x: type`, an unknown built-in), with the construct as the
  reason. A named type that cannot be read is `term()`, inexact.
  """
  @spec spec(tuple(), module()) :: {:ok, [translated()], translated()} | {:error, term()}
  def spec(clause, module) do
    case debound(clause) do
      {:type, _, :fun, [{:type, _, :product, args}, return]} ->
        {:ok, Enum.map(args, &named_type(&1, module)), named_type(return, module)}

      other ->
        {:error, {:spec, other}}
    end
  catch
    {:unsupported, reason} -> {:error, reason}
  end

  @doc "Translates one type AST in the context of `module`."
  @spec type(tuple(), module()) :: {:ok, translated()} | {:error, term()}
  def type(ast, module) do
    {:ok, named_type(ast, module)}
  catch
    {:unsupported, reason} -> {:error, reason}
  end

  defp translate({:translated, value}, _env), do: value
  defp translate(:widened, _env), do: {term(), false}
  defp translate({:recursive_ref, id}, env), do: env.ref.(id)

  defp translate({:ann_type, _, [_var, t]}, env), do: translate(t, env)
  defp translate({:paren_type, _, [t]}, env), do: translate(t, env)
  defp translate({:atom, _, a}, _env), do: {atom([a]), true}
  defp translate({:integer, _, _}, _env), do: {integer(), false}
  defp translate({:char, _, _}, _env), do: {integer(), false}
  defp translate({:op, _, _, _}, _env), do: {integer(), false}
  defp translate({:op, _, _, _, _}, _env), do: {integer(), false}
  defp translate({:var, _, :_}, _env), do: {term(), true}
  defp translate({:var, _, _}, _env), do: {term(), false}

  defp translate({:type, _, name, args}, env), do: builtin(name, args, env)
  defp translate(other, _env), do: throw({:unsupported, other})

  defp builtin(:union, members, env) do
    Enum.reduce(members, {none(), true}, fn member, {acc, exact} ->
      {descr, member_exact} = translate(member, env)
      combined = if is_map_key(env, :ref), do: equation_union(acc, descr), else: union(acc, descr)
      {combined, exact and member_exact}
    end)
  end

  defp builtin(name, [], _env) when name in [:term, :any], do: {term(), true}
  defp builtin(:dynamic, [], _env), do: {dynamic(), true}
  defp builtin(name, [], _env) when name in [:none, :no_return], do: {none(), true}
  defp builtin(name, [], _env) when name in [:atom, :module, :node], do: {atom(), true}
  defp builtin(:boolean, [], _env), do: {boolean(), true}
  defp builtin(:integer, [], _env), do: {integer(), true}

  defp builtin(name, _args, _env)
       when name in [:non_neg_integer, :pos_integer, :neg_integer, :range, :arity, :byte, :char],
       do: {integer(), false}

  defp builtin(:float, [], _env), do: {float(), true}
  defp builtin(:number, [], _env), do: {union(integer(), float()), true}
  defp builtin(:binary, [], _env), do: {binary(), true}
  defp builtin(:bitstring, [], _env), do: {bitstring(), true}
  defp builtin(:binary, [{:integer, _, 0}, {:integer, _, 8}], _env), do: {binary(), true}
  defp builtin(:binary, [{:integer, _, 0}, {:integer, _, 1}], _env), do: {bitstring(), true}

  defp builtin(:binary, [{:integer, _, m}, {:integer, _, n}], _env)
       when rem(m, 8) == 0 and rem(n, 8) == 0,
       do: {binary(), false}

  defp builtin(:binary, [_, _], _env), do: {bitstring(), false}
  defp builtin(:nonempty_binary, [], _env), do: {binary(), false}
  defp builtin(:nonempty_bitstring, [], _env), do: {bitstring(), false}
  defp builtin(:pid, [], _env), do: {pid(), true}
  defp builtin(:port, [], _env), do: {port(), true}
  defp builtin(:reference, [], _env), do: {reference(), true}
  defp builtin(:identifier, [], _env), do: {union(pid(), union(port(), reference())), true}
  defp builtin(nil, [], _env), do: {empty_list(), true}
  defp builtin(:list, [], _env), do: {list(term()), true}

  defp builtin(:list, [elem], env) do
    {descr, exact} = translate(elem, env)
    {list(descr), exact}
  end

  defp builtin(:nonempty_list, [], _env), do: {non_empty_list(term()), true}

  defp builtin(:nonempty_list, [elem], env) do
    {descr, exact} = translate(elem, env)
    {non_empty_list(descr), exact}
  end

  defp builtin(:maybe_improper_list, [], _env),
    do: {union(empty_list(), non_empty_list(term(), term())), true}

  defp builtin(:maybe_improper_list, [elem, tail], env) do
    {e, e_exact} = translate(elem, env)
    {t, t_exact} = translate(tail, env)
    {union(empty_list(), non_empty_list(e, union(t, empty_list()))), e_exact and t_exact}
  end

  defp builtin(:nonempty_maybe_improper_list, [], _env),
    do: {non_empty_list(term(), term()), true}

  defp builtin(:nonempty_maybe_improper_list, [elem, tail], env) do
    {e, e_exact} = translate(elem, env)
    {t, t_exact} = translate(tail, env)
    {non_empty_list(e, union(t, empty_list())), e_exact and t_exact}
  end

  defp builtin(:nonempty_improper_list, [elem, tail], env) do
    {e, e_exact} = translate(elem, env)
    {t, t_exact} = translate(tail, env)
    {non_empty_list(e, t), e_exact and t_exact}
  end

  defp builtin(name, [], _env) when name in [:string, :charlist],
    do: {list(integer()), false}

  defp builtin(name, [], _env) when name in [:nonempty_string, :nonempty_charlist],
    do: {non_empty_list(integer()), false}

  # The integer element still over-approximates byte().
  defp builtin(:iolist, [], _env), do: {iolist(), false}
  defp builtin(:iodata, [], _env), do: {union(binary(), iolist()), false}
  defp builtin(:tuple, :any, _env), do: {tuple(), true}

  defp builtin(:tuple, elems, env) when is_list(elems) do
    {descrs, exact} = translate_all(elems, env)
    {tuple(descrs), exact}
  end

  defp builtin(:mfa, [], _env), do: {tuple([atom(), atom(), integer()]), false}
  defp builtin(:timeout, [], _env), do: {union(integer(), atom([:infinity])), false}
  defp builtin(:map, :any, _env), do: {open_map(), true}
  defp builtin(:map, [], _env), do: {empty_map(), true}
  defp builtin(:map, assocs, env) when is_list(assocs), do: map(assocs, env)
  defp builtin(name, [], _env) when name in [:fun, :function], do: {fun(), true}
  defp builtin(:fun, [{:type, _, :any}, _return], _env), do: {fun(), false}

  # Function types are contravariant in their arguments: widening an
  # argument narrows the function type, so an inexact argument can only be
  # over-approximated by the top function of that arity.
  defp builtin(:fun, [{:type, _, :product, args}, return], env) do
    {arg_descrs, args_exact} = translate_all(args, env)
    {ret, ret_exact} = translate(return, env)

    if args_exact,
      do: fun_type(arg_descrs, ret, ret_exact),
      else: {fun_of_arity(length(args)), false}
  end

  # A record type is `#name{}` whether the record is a classic tuple-based
  # one or an OTP 29 native record (a distinct term type the lattice does
  # not have); the BEAM does not say which, so it is any term, inexact.
  defp builtin(:record, _name_and_fields, _env), do: {term(), false}

  defp builtin(name, args, _env), do: throw({:unsupported, {name, length(args)}})

  defp translate_all(types, env) do
    Enum.map_reduce(types, true, fn type, exact ->
      {descr, type_exact} = translate(type, env)
      {descr, exact and type_exact}
    end)
  end

  if @recursive do
    defp iolist do
      # Keep the recursive node in a list field. Its equation unfolds to
      # the element union, including another list of those same elements.
      tail = union(binary(), empty_list())

      %{element: element} =
        Module.Types.Descr.recursive(%{
          element: fn recur ->
            lists = non_empty_list(recur.(:element), tail)
            union(union(integer(), tail), lists)
          end
        })

      union(empty_list(), non_empty_list(element, tail))
    end
  else
    defp iolist, do: union(empty_list(), non_empty_list(term(), union(binary(), empty_list())))
  end

  # Literal map types are closed. A non-literal key opens the map; every
  # literal field of an open map is made optional too, since the open
  # part may already cover it (Dialyzer's reading), and a required field
  # would under-approximate.
  defp map(assocs, env) do
    {fields, open?, exact} =
      Enum.reduce(assocs, {[], false, true}, fn
        {:type, _, kind, [{:atom, _, key}, value]}, {fields, open?, exact}
        when kind in [:map_field_exact, :map_field_assoc] ->
          {descr, value_exact} = translate(value, env)
          {[{key, descr, kind == :map_field_assoc} | fields], open?, exact and value_exact}

        {:type, _, kind, [_key, value]}, {fields, _open?, _exact}
        when kind in [:map_field_exact, :map_field_assoc] ->
          {_descr, _value_exact} = translate(value, env)
          {fields, true, false}

        other, _acc ->
          throw({:unsupported, other})
      end)

    fields = Enum.reverse(fields)

    if open? do
      {open_map(for {key, descr, _optional?} <- fields, do: {key, field(descr, true)}), exact}
    else
      {closed_map(for {key, descr, optional?} <- fields, do: {key, field(descr, optional?)}),
       exact}
    end
  end

  # Inline aliases first, retaining a reference only where a data constructor
  # can hold a folded node. Each equation then closes over an immutable AST:
  # unfolding a node never reads a BEAM or expands an alias again.
  defp named_type(ast, module) do
    {body, equations} = prepare(ast, %{module: module, stack: [], field?: false}, @depth, %{})
    translate(body, recursive_env(equations))
  end

  if @recursive do
    defp recursive_env(equations) when map_size(equations) > 0 do
      # Exactness is conservative across mutually recursive equations. A
      # widened leaf must also widen any function type taking that cycle.
      probe = %{ref: fn _ -> {term(), true} end}
      exact? = Enum.all?(equations, fn {_, body} -> elem(translate(body, probe), 1) end)

      generators =
        Map.new(equations, fn {id, body} ->
          {id,
           fn recur ->
             elem(translate(body, %{ref: fn key -> {recur.(key), exact?} end}), 0)
           end}
        end)

      nodes = Module.Types.Descr.recursive(generators)
      %{ref: fn id -> {Map.fetch!(nodes, id), exact?} end}
    end

    defp recursive_env(_equations), do: %{}

    defp equation_union(left, right), do: Module.Types.Descr.bare_union(left, right)
  else
    defp recursive_env(_equations), do: %{}
    defp equation_union(left, right), do: union(left, right)
  end

  defp prepare(_ast, _env, 0, eqs), do: {:widened, eqs}

  defp prepare({:user_type, _, name, args}, env, d, eqs),
    do: prepare_named(env.module, name, args, env, d, eqs)

  defp prepare({:remote_type, _, [{:atom, _, mod}, {:atom, _, name}, args]}, env, d, eqs),
    do: prepare_named(mod, name, args, env, d, eqs)

  defp prepare({:type, _, kind, []} = ast, _env, _d, eqs) when kind in [:iolist, :iodata],
    do: {{:translated, translate(ast, %{})}, eqs}

  # A union directly inside a field needs its own node. Computing (T | atom())
  # while building T would force T before its enclosing constructor exists.
  defp prepare({:type, line, :union, members}, %{field?: true} = env, d, eqs) do
    {members, eqs} = Enum.map_reduce(members, eqs, &prepare(&1, env, d, &2))
    body = {:type, line, :union, members}

    if map_size(eqs) > 0 and contains_ref?(body) do
      id = make_ref()
      {{:recursive_ref, id}, Map.put(eqs, id, body)}
    else
      {body, eqs}
    end
  end

  defp prepare({:type, line, kind, [key, value]}, env, d, eqs)
       when kind in [:map_field_assoc, :map_field_exact] do
    {value, eqs} = prepare(value, %{env | field?: true}, d, eqs)
    {{:type, line, kind, [key, value]}, eqs}
  end

  defp prepare({:type, line, kind, args}, env, d, eqs) when is_list(args) do
    # Only these positions store a child descriptor without inspecting it.
    # In particular, keep the old widening through function arrows and
    # improper list tails, whose variance/normalization needs separate care.
    field? = kind in [:tuple, :list, :nonempty_list]
    safe? = field? or kind in [:map, :union]
    stack = if safe?, do: env.stack, else: Enum.map(env.stack, fn {k, a, _} -> {k, a, nil} end)
    env = %{env | field?: field?, stack: stack}
    {args, eqs} = Enum.map_reduce(args, eqs, &prepare(&1, env, d, &2))
    {{:type, line, kind, args}, eqs}
  end

  defp prepare({:ann_type, _, [_, t]}, env, d, eqs), do: prepare(t, env, d, eqs)
  defp prepare({:paren_type, _, [t]}, env, d, eqs), do: prepare(t, env, d, eqs)
  defp prepare(ast, _env, _d, eqs), do: {ast, eqs}

  defp contains_ref?({:recursive_ref, _}), do: true

  defp contains_ref?({:type, _, _, args}) when is_list(args),
    do: Enum.any?(args, &contains_ref?/1)

  defp contains_ref?(_ast), do: false

  defp prepare_named(mod, name, args, env, d, eqs) do
    key = {mod, name, length(args)}
    args = Enum.map(args, &qualify(&1, env.module))

    case List.keyfind(env.stack, key, 0) do
      {_, ^args, id} when @recursive and env.field? and not is_nil(id) ->
        {{:recursive_ref, id}, Map.put_new(eqs, id, nil)}

      nil ->
        prepare_definition(key, args, env, d, eqs)

      _ ->
        {:widened, eqs}
    end
  end

  defp prepare_definition({mod, name, arity} = key, args, env, d, eqs) do
    case fetch_type(mod, name, arity) do
      {:ok, params, body} ->
        id = make_ref()
        subst = Map.new(Enum.zip(params, args), fn {{:var, _, var}, arg} -> {var, arg} end)
        env = %{module: mod, stack: [{key, args, id} | env.stack], field?: false}
        {body, eqs} = prepare(substitute(body, subst), env, d - 1, eqs)
        eqs = if Map.has_key?(eqs, id), do: Map.put(eqs, id, body), else: eqs
        {body, eqs}

      :error ->
        {:widened, eqs}
    end
  end

  # Type definitions are read from the module's BEAM once per process.
  defp fetch_type(mod, name, arity) do
    types =
      case Process.get({__MODULE__, mod}) do
        nil ->
          types =
            case Code.Typespec.fetch_types(mod) do
              {:ok, types} -> types
              :error -> []
            end

          Process.put({__MODULE__, mod}, types)
          types

        types ->
          types
      end

    case Enum.find(types, fn {_kind, {n, _body, params}} ->
           n == name and length(params) == arity
         end) do
      {_kind, {^name, body, params}} -> {:ok, params, body}
      nil -> :error
    end
  end

  defp qualify({:user_type, l, n, args}, module),
    do:
      {:remote_type, l, [{:atom, l, module}, {:atom, l, n}, Enum.map(args, &qualify(&1, module))]}

  defp qualify({:type, l, n, args}, module) when is_list(args),
    do: {:type, l, n, Enum.map(args, &qualify(&1, module))}

  defp qualify({:remote_type, l, [m, n, args]}, module),
    do: {:remote_type, l, [m, n, Enum.map(args, &qualify(&1, module))]}

  defp qualify({:ann_type, l, [v, t]}, module), do: {:ann_type, l, [v, qualify(t, module)]}
  defp qualify(other, _module), do: other

  # `when x: type` constraints are substituted into the clause.
  defp debound({:type, l, :bounded_fun, [fun, constraints]}) do
    subst =
      Map.new(constraints, fn
        {:type, _, :constraint, [{:atom, _, :is_subtype}, [{:var, _, name}, t]]} -> {name, t}
        other -> throw({:unsupported, other})
      end)

    {:type, l, :fun, substitute(elem(fun, 3), subst)}
  end

  defp debound(spec), do: spec

  defp substitute({:var, _, name} = var, subst), do: Map.get(subst, name, var)

  defp substitute({:type, l, n, args}, subst) when is_list(args),
    do: {:type, l, n, Enum.map(args, &substitute(&1, subst))}

  defp substitute({:user_type, l, n, args}, subst),
    do: {:user_type, l, n, Enum.map(args, &substitute(&1, subst))}

  defp substitute({:remote_type, l, [m, n, args]}, subst),
    do: {:remote_type, l, [m, n, Enum.map(args, &substitute(&1, subst))]}

  defp substitute({:ann_type, l, [v, t]}, subst), do: {:ann_type, l, [v, substitute(t, subst)]}
  defp substitute(list, subst) when is_list(list), do: Enum.map(list, &substitute(&1, subst))
  defp substitute(other, _subst), do: other
end
