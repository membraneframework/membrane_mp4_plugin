defmodule Membrane.MP4.Container.ParseHelper do
  @moduledoc false
  use Bunch

  import Bitwise

  alias Membrane.MP4.Container
  alias Membrane.MP4.Container.{Header, PackedList, Schema}

  @type context_t() :: %{atom() => integer()}

  # QuickTime allows a list of child boxes to end with a 32-bit zero
  @quicktime_terminator <<0::32>>

  @spec parse_boxes(binary, Schema.t(), context_t(), Container.t()) ::
          {:ok, Container.t(), binary(), context_t()}
          | {:error, Container.parse_error_context_t()}
  def parse_boxes(data, schema, context, acc) do
    do_parse_boxes(data, schema, context, acc)
  end

  defp do_parse_boxes(<<>>, _schema, context, acc) do
    {:ok, Enum.reverse(acc), <<>>, context}
  end

  defp do_parse_boxes(data, %Schema{boxes_layout: boxes_layout} = schema, context, acc) do
    withl header:
            {:ok, %{name: name, content_size: content_size, header_size: header_size}, rest} <-
              Header.parse(data, schema),
          content: <<content::binary-size(^content_size), data::binary>> <- rest,
          allowed: {:ok, box_schema} <- Map.fetch(boxes_layout, name),
          black_box?: false <- box_schema.black_box?,
          try:
            {:ok, {fields, rest}, context} <- parse_fields(content, box_schema.fields, context),
          try:
            {:ok, children, rest, context} <-
              do_parse_boxes(
                rest,
                %Schema{schema | boxes_layout: box_schema.children},
                context,
                []
              ),
          leftover: true <- rest in [<<>>, @quicktime_terminator] do
      box = %{fields: fields, children: children, size: content_size, header_size: header_size}
      do_parse_boxes(data, schema, context, [{name, box} | acc])
    else
      header: {:error, {:unknown_box, name, header_size, content_size}} ->
        case data do
          <<_header::binary-size(^header_size), content::binary-size(^content_size),
            remaining::binary>> ->
            box = %{name: name, content: content, size: content_size, header_size: header_size}
            do_parse_boxes(remaining, schema, context, [{:unknown, box} | acc])

          _not_enough ->
            {:ok, Enum.reverse(acc), data, context}
        end

      header: _error ->
        # more data needed
        {:ok, Enum.reverse(acc), data, context}

      content: _error ->
        # more data needed
        {:ok, Enum.reverse(acc), data, context}

      black_box?: true ->
        box = %{content: content, size: content_size, header_size: header_size}
        do_parse_boxes(data, schema, context, [{name, box} | acc])

      # a name from the schema, but not one expected in this parent box
      allowed: :error ->
        name = name |> Atom.to_string() |> String.pad_trailing(4)
        box = %{name: name, content: content, size: content_size, header_size: header_size}
        do_parse_boxes(data, schema, context, [{:unknown, box} | acc])

      leftover: false ->
        {:error, [box: name, reason: {:non_empty_leftover, rest}]}

      try: {:error, context} ->
        {:error, [box: name] ++ context}
    end
  end

  defp parse_fields(data, fields, context) do
    do_parse_fields(data, fields, context, %{})
  end

  defp do_parse_fields(data, [], context, acc) do
    {:ok, {acc, data}, context}
  end

  defp do_parse_fields(data, [{name, type} | fields], context, acc) do
    case parse_field(data, {name, type}, context) do
      {:ok, {term, rest}, context} ->
        acc = Map.put(acc, name, term)
        do_parse_fields(rest, fields, context, acc)

      {:ok, :ignore, context} ->
        do_parse_fields(data, fields, context, acc)

      {:error, context} ->
        {:error, context}
    end
  end

  @doc false
  @spec parse_field(bitstring(), term(), context_t()) ::
          {:ok, {term(), bitstring()} | :ignore, context_t()} | {:error, term()}
  def parse_field(data, {:reserved, reserved}, context) do
    size = bit_size(reserved)

    case data do
      <<^reserved::bitstring-size(^size), rest::bitstring>> -> {:ok, {[], rest}, context}
      data -> parse_field_error(data, :reserved, expected: reserved)
    end
  end

  def parse_field(data, {:ignored, default}, context) do
    size = bit_size(default)

    case data do
      <<_ignored::bitstring-size(^size), rest::bitstring>> -> {:ok, {[], rest}, context}
      data -> parse_field_error(data, :ignored)
    end
  end

  def parse_field(data, {name, {type, store: context_name, when: when_clause}}, context) do
    if handle_when(when_clause, context) do
      parse_field(data, {name, {type, store: context_name}}, context)
    else
      {:ok, :ignore, context}
    end
  end

  def parse_field(data, {name, {type, store: context_name}}, context) do
    {:ok, result, context} = parse_field(data, {name, type}, context)
    {value, _rest} = result
    context = Map.put(context, context_name, value)
    {:ok, result, context}
  end

  def parse_field(data, {name, {type, when: when_clause}}, context) do
    if handle_when(when_clause, context) do
      parse_field(data, {name, type}, context)
    else
      {:ok, :ignore, context}
    end
  end

  def parse_field(data, {name, subfields}, context) when is_list(subfields) do
    case parse_fields(data, subfields, context) do
      {:ok, result, context} -> {:ok, result, context}
      {:error, context} -> parse_field_error(data, name, context)
    end
  end

  def parse_field(data, {name, {:int, size}}, context) do
    case data do
      <<int::signed-integer-size(^size), rest::bitstring>> ->
        {:ok, {int, rest}, context}

      _unknown_format ->
        parse_field_error(data, name)
    end
  end

  def parse_field(data, {name, {:uint, size}}, context) do
    case data do
      <<uint::integer-size(^size), rest::bitstring>> ->
        {:ok, {uint, rest}, context}

      _unknown_format ->
        parse_field_error(data, name)
    end
  end

  def parse_field(data, {name, {:fp, int_size, frac_size}}, context) do
    case data do
      <<int::integer-size(^int_size), frac::integer-size(^frac_size), rest::bitstring>> ->
        {:ok, {{int, frac}, rest}, context}

      _unknown_format ->
        parse_field_error(data, name)
    end
  end

  def parse_field(data, {_name, :bin}, context) do
    {:ok, {data, <<>>}, context}
  end

  def parse_field(data, {name, {type, size}}, context) when type in [:bin, :str] do
    case data do
      <<bin::bitstring-size(^size), rest::bitstring>> -> {:ok, {bin, rest}, context}
      _unknown_format -> parse_field_error(data, name)
    end
  end

  def parse_field(data, {_name, :str}, context) do
    case String.split(data, "\0", parts: 2) do
      [str, rest] ->
        {:ok, {str, rest}, context}

      [str] ->
        {:ok, {str, <<>>}, context}
    end
  end

  def parse_field(data, {name, {:list, type}}, context) do
    case entry_bit_width(type, context) do
      :variable -> parse_to_list(data, name, type, context)
      0 -> {:ok, {[], data}, context}
      width -> parse_to_packed_list(data, name, type, width, context)
    end
  end

  def parse_field(data, {name, {:list, type, length: length_key}}, context) do
    count = Map.fetch!(context, length_key)
    parse_sized_list(data, name, type, entry_bit_width(type, context), count, context)
  end

  def parse_field(data, {name, _type}, _context), do: parse_field_error(data, name)

  defp parse_to_list(<<>>, _name, _type, context) do
    {:ok, {[], <<>>}, context}
  end

  defp parse_to_list(data, name, type, context) do
    with {:ok, {term, rest}, context} <- parse_field(data, {name, type}, context),
         {:ok, {terms, rest}, context} <- parse_to_list(rest, name, type, context) do
      {:ok, {[term | terms], rest}, context}
    end
  end

  defp parse_to_packed_list(data, name, type, width, context) do
    case rem(bit_size(data), width) do
      0 ->
        {:ok, {%PackedList{data: data, width: width, type: type, context: context}, <<>>},
         context}

      leftover ->
        parse_field_error(
          binary_part(data, byte_size(data) - div(leftover, 8), div(leftover, 8)),
          name
        )
    end
  end

  # a 0-bit-wide entry has no bytes behind it, so the declared count must not allocate
  defp parse_sized_list(data, _name, _type, 0, _count, context), do: {:ok, {[], data}, context}

  defp parse_sized_list(data, name, type, width, count, context) do
    size = width * count

    case data do
      <<entries::bitstring-size(^size), rest::bitstring>> ->
        with {:ok, entries} <- parse_entries(entries, name, type, context, []) do
          {:ok, {entries, rest}, context}
        end

      _too_short ->
        parse_field_error(data, name)
    end
  end

  defp parse_entries(<<>>, _name, _type, _context, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_entries(entries, name, type, context, acc) do
    case parse_field(entries, {name, type}, context) do
      {:ok, {entry, rest}, ^context} -> parse_entries(rest, name, type, context, [entry | acc])
      {:error, _reason} = error -> error
    end
  end

  defp entry_bit_width(fields, context) when is_list(fields) do
    widths = Enum.map(fields, &entry_bit_width(&1, context))
    if :variable in widths, do: :variable, else: Enum.sum(widths)
  end

  defp entry_bit_width({kind, value}, _context) when kind in [:reserved, :ignored] do
    bit_size(value)
  end

  defp entry_bit_width({type, when: when_clause}, context) do
    if handle_when(when_clause, context), do: entry_bit_width(type, context), else: 0
  end

  defp entry_bit_width({type, size}, _context)
       when type in [:int, :uint, :bin, :str] and is_integer(size) do
    size
  end

  defp entry_bit_width({:fp, int_size, frac_size}, _context) do
    int_size + frac_size
  end

  defp entry_bit_width({_type, [{:store, _context_name} | _opts]}, _context) do
    :variable
  end

  defp entry_bit_width({:list, _type}, _context) do
    :variable
  end

  defp entry_bit_width({name, type}, context) when is_atom(name) do
    entry_bit_width(type, context)
  end

  defp entry_bit_width(_type, _context) do
    :variable
  end

  defp parse_field_error(data, name, context \\ [])

  defp parse_field_error(data, name, []) do
    {:error, field: name, data: data}
  end

  defp parse_field_error(_data, name, context) do
    {:error, [field: name] ++ context}
  end

  defp handle_when({key, condition}, context) do
    with {:ok, value} <- Map.fetch(context, key) do
      case condition do
        [value: cond_value] -> value == cond_value
        [mask: mask] -> (mask &&& value) == mask
      end
    else
      :error ->
        raise "MP4 schema field #{key} not found in context"
    end
  end
end
