defmodule Narada.Chat.MessageParams do
  @moduledoc """
  The checked parameters of a message send, edit, delete or reaction, as the domain takes them.

  `NaradaWeb.MessageParams` builds these structs from request maps and checks JSON types only;
  the database checks stay in `Narada.Chat`. Admin sends build `Send` directly.

  `fingerprint_input/1` of each struct is the request that `Narada.Ledger.fingerprint/1`
  hashes to decide whether a retry is the same request. It is a string-keyed map of the
  listed keys only, without any key that is `nil` or equal to its default, and without the
  operation id (the id names the request, it is not part of it). A field added to a struct
  later enters the map only when it differs from its default, so stored fingerprints stay
  valid. Equal requests give equal input however they were sent: `{"body":"x"}` and
  `{"body":"x","silent":false}` are the same request.
  """

  @doc "The fingerprint input of any of the structs below."
  @spec fingerprint_input(struct()) :: %{String.t() => term()}
  def fingerprint_input(%module{} = params), do: module.fingerprint_input(params)

  @doc false
  @spec compact(struct(), [atom()]) :: %{String.t() => term()}
  def compact(%module{} = params, keys) do
    defaults = struct(module)

    Enum.reduce(keys, %{}, fn key, acc ->
      value = Map.fetch!(params, key)

      if is_nil(value) or value == Map.fetch!(defaults, key),
        do: acc,
        else: Map.put(acc, Atom.to_string(key), value)
    end)
  end

  defmodule Send do
    @moduledoc """
    A message send. `client_message_id` names the request for retries. `attachments` are the
    verified upload session ids to attach, in client order.
    """
    defstruct [
      :client_message_id,
      :body,
      :reply_to_id,
      type: "text",
      custom: %{},
      silent: false,
      attachments: []
    ]

    @type t :: %__MODULE__{
            client_message_id: String.t() | nil,
            body: String.t() | nil,
            type: String.t(),
            custom: map(),
            silent: boolean(),
            reply_to_id: String.t() | nil,
            attachments: [String.t()]
          }

    @spec fingerprint_input(t()) :: %{String.t() => term()}
    def fingerprint_input(%__MODULE__{} = params),
      do:
        Narada.Chat.MessageParams.compact(params, [
          :body,
          :type,
          :custom,
          :silent,
          :reply_to_id,
          :attachments
        ])
  end

  defmodule Edit do
    @moduledoc "A body edit, applied when the message is still at `expected_revision`."
    defstruct [:operation_id, :message_id, :expected_revision, :body]

    @type t :: %__MODULE__{
            operation_id: String.t() | nil,
            message_id: String.t(),
            expected_revision: pos_integer(),
            body: String.t()
          }

    @spec fingerprint_input(t()) :: %{String.t() => term()}
    def fingerprint_input(%__MODULE__{} = params),
      do: Narada.Chat.MessageParams.compact(params, [:message_id, :body, :expected_revision])
  end

  defmodule Delete do
    @moduledoc "A delete for everyone, applied when the message is still at `expected_revision`."
    defstruct [:operation_id, :message_id, :expected_revision]

    @type t :: %__MODULE__{
            operation_id: String.t() | nil,
            message_id: String.t(),
            expected_revision: pos_integer()
          }

    @spec fingerprint_input(t()) :: %{String.t() => term()}
    def fingerprint_input(%__MODULE__{} = params),
      do: Narada.Chat.MessageParams.compact(params, [:message_id, :expected_revision])
  end

  defmodule Reaction do
    @moduledoc "Sets the caller's reaction `emoji` on a message present or absent."
    defstruct [:operation_id, :message_id, :emoji, :present]

    @type t :: %__MODULE__{
            operation_id: String.t() | nil,
            message_id: String.t(),
            emoji: String.t(),
            present: boolean()
          }

    @spec fingerprint_input(t()) :: %{String.t() => term()}
    def fingerprint_input(%__MODULE__{} = params),
      do: Narada.Chat.MessageParams.compact(params, [:message_id, :emoji, :present])
  end
end
